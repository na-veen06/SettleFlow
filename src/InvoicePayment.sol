// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";

/// @title InvoicePayment
/// @author SettleFlow
/// @notice Creates, manages, and processes merchant invoices using an ERC20 payment token.
/// @dev
/// - Each invoice belongs to the address that creates it.
/// - Customers pay invoices directly to the corresponding merchant.
/// - Merchants can configure their own invoice issuance policies.
/// - Default policy limits assume a payment token with 6 decimal places.
/// - Daily invoice usage is tracked using UTC calendar days.
/// - Invoice creation limits apply to the merchant address, which should be
///   the merchant's Smart Account when used with Account Abstraction.
/// - Due dates are recorded as metadata and are not enforced by payment logic.
contract InvoicePayment is ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice Represents the lifecycle state of an invoice.
    enum InvoiceStatus {
        Pending,
        Paid,
        Cancelled
    }

    /// @notice Stores the details and payment status of an invoice.
    struct Invoice {
        /// @notice Unique identifier of the invoice.
        uint256 id;
        /// @notice Address of the merchant who created the invoice.
        address merchant;
        /// @notice Amount payable in the payment token's smallest unit.
        uint256 amount;
        /// @notice Unix timestamp representing the invoice due date.
        /// @dev A value of zero indicates that no due date was specified.
        uint256 dueDate;
        /// @notice Address of the customer who paid the invoice.
        /// @dev Remains address(0) until the invoice is paid.
        address payer;
        /// @notice Current lifecycle status of the invoice.
        InvoiceStatus status;
    }

    /// @notice Stores invoice issuance limits and daily usage for a merchant.
    struct MerchantPolicy {
        /// @notice Maximum permitted amount for a single invoice.
        uint256 maxInvoiceAmount;
        /// @notice Maximum combined value of invoices created in one UTC day.
        uint256 dailyInvoiceValueLimit;
        /// @notice Maximum number of invoices that can be created in one UTC day.
        uint256 dailyInvoiceCountLimit;
        /// @notice UTC day identifier associated with the usage counters.
        uint256 currentDay;
        /// @notice Total value of invoices created during the current UTC day.
        uint256 dailyInvoiceValue;
        /// @notice Number of invoices created during the current UTC day.
        uint256 dailyInvoiceCount;
        /// @notice Indicates whether the merchant has an initialized policy.
        bool configured;
    }

    /// @notice Default maximum amount permitted for one invoice.
    /// @dev Equivalent to 1,000 tokens when the payment token has 6 decimals.
    uint256 public constant DEFAULT_MAX_INVOICE_AMOUNT = 1_000 * 10 ** 6;

    /// @notice Default maximum combined invoice value per UTC day.
    /// @dev Equivalent to 10,000 tokens when the payment token has 6 decimals.
    uint256 public constant DEFAULT_DAILY_VALUE_LIMIT = 10_000 * 10 ** 6;

    /// @notice Default maximum number of invoices a merchant can create per UTC day.
    uint256 public constant DEFAULT_DAILY_COUNT_LIMIT = 100;

    /// @notice ERC20 token used for invoice payments.
    /// @dev Immutable after contract deployment.
    IERC20 public immutable PAYMENT_TOKEN;

    /// @notice Total number of invoices created by all merchants.
    /// @dev Also used to generate globally unique invoice identifiers.
    uint256 public invoiceCount;

    /// @notice Stores invoices by their unique identifier.
    mapping(uint256 => Invoice) public invoices;

    /// @dev Stores individual issuance policies and usage counters by merchant address.
    mapping(address => MerchantPolicy) private merchantPolicies;

    /// @notice Emitted when a merchant successfully creates an invoice.
    /// @param invoiceId Unique identifier assigned to the invoice.
    /// @param merchant Address that created the invoice.
    /// @param amount Invoice amount in the payment token's smallest unit.
    /// @param dueDate Unix timestamp of the invoice due date, or zero if unspecified.
    event InvoiceCreated(uint256 indexed invoiceId, address indexed merchant, uint256 amount, uint256 dueDate);

    /// @notice Emitted when a customer successfully pays an invoice.
    /// @param invoiceId Identifier of the paid invoice.
    /// @param merchant Address receiving the payment.
    /// @param payer Address that paid the invoice.
    /// @param amount Amount transferred in the payment token's smallest unit.
    event InvoicePaid(uint256 indexed invoiceId, address indexed merchant, address indexed payer, uint256 amount);

    /// @notice Emitted when a merchant cancels a pending invoice.
    /// @param invoiceId Identifier of the cancelled invoice.
    /// @param merchant Address that cancelled the invoice.
    event InvoiceCancelled(uint256 indexed invoiceId, address indexed merchant);

    /// @notice Emitted when a merchant updates their invoice issuance policy.
    /// @param merchant Address whose policy was updated.
    /// @param maxInvoiceAmount New maximum amount per invoice.
    /// @param dailyInvoiceValueLimit New maximum combined invoice value per UTC day.
    /// @param dailyInvoiceCountLimit New maximum number of invoices per UTC day.
    event MerchantPolicyUpdated(
        address indexed merchant,
        uint256 maxInvoiceAmount,
        uint256 dailyInvoiceValueLimit,
        uint256 dailyInvoiceCountLimit
    );

    /// @notice The supplied payment token address is zero.
    error InvalidTokenAddress();

    /// @notice The invoice amount is zero.
    error InvalidAmount();

    /// @notice The supplied due date is not in the future.
    error InvalidDueDate();

    /// @notice The requested invoice does not exist.
    error InvoiceNotFound();

    /// @notice The invoice is not in the Pending state.
    error InvoiceNotPending();

    /// @notice A merchant attempted to pay their own invoice.
    error SelfPaymentNotAllowed();

    /// @notice The caller is not the merchant who created the invoice.
    error NotInvoiceMerchant();

    /// @notice One or more merchant policy limits are zero or inconsistent.
    error InvalidPolicyConfiguration();

    /// @notice The invoice amount exceeds the merchant's per-invoice limit.
    error InvoiceAmountExceedsLimit();

    /// @notice Creating the invoice would exceed the merchant's daily value limit.
    error DailyInvoiceValueLimitExceeded();

    /// @notice Creating the invoice would exceed the merchant's daily count limit.
    error DailyInvoiceCountLimitExceeded();

    /// @notice Sets the ERC20 payment token used by the contract.
    /// @dev The token address must be nonzero. The constructor does not verify
    ///      the token's decimal configuration or implementation.
    /// @param _paymentToken Address of the ERC20 payment token.
    constructor(address _paymentToken) {
        if (_paymentToken == address(0)) {
            revert InvalidTokenAddress();
        }

        PAYMENT_TOKEN = IERC20(_paymentToken);
    }

    /// @notice Creates a new invoice for the calling merchant.
    /// @dev
    /// - The caller becomes the merchant of the invoice.
    /// - Enforces and records the caller's invoice issuance policy usage.
    /// - A due date of zero means that the invoice has no specified due date.
    /// - A nonzero due date must be later than the current block timestamp.
    /// @param amount Invoice amount in the payment token's smallest unit.
    /// @param dueDate Unix timestamp representing the due date, or zero for no due date.
    /// @return invoiceId Unique identifier assigned to the newly created invoice.
    function createInvoice(uint256 amount, uint256 dueDate) external returns (uint256 invoiceId) {
        if (amount == 0) {
            revert InvalidAmount();
        }

        // A due date of zero means no due date.
        if (dueDate != 0 && dueDate <= block.timestamp) {
            revert InvalidDueDate();
        }

        _enforceAndRecordInvoiceUsage(msg.sender, amount);

        invoiceId = ++invoiceCount;

        invoices[invoiceId] = Invoice({
            id: invoiceId,
            merchant: msg.sender,
            amount: amount,
            dueDate: dueDate,
            payer: address(0),
            status: InvoiceStatus.Pending
        });

        emit InvoiceCreated(invoiceId, msg.sender, amount, dueDate);
    }

    /// @notice Configures the calling merchant's invoice issuance limits.
    /// @dev
    /// - A merchant can only update their own policy.
    /// - All three limits must be greater than zero.
    /// - The maximum invoice amount cannot exceed the daily value limit.
    /// - Existing daily usage is preserved when policy limits are changed.
    /// @param maxInvoiceAmount Maximum permitted amount for one invoice.
    /// @param dailyInvoiceValueLimit Maximum combined invoice value per UTC day.
    /// @param dailyInvoiceCountLimit Maximum number of invoices per UTC day.
    function setMerchantPolicy(uint256 maxInvoiceAmount, uint256 dailyInvoiceValueLimit, uint256 dailyInvoiceCountLimit)
        external
    {
        if (
            maxInvoiceAmount == 0 || dailyInvoiceValueLimit == 0 || dailyInvoiceCountLimit == 0
                || maxInvoiceAmount > dailyInvoiceValueLimit
        ) {
            revert InvalidPolicyConfiguration();
        }

        MerchantPolicy storage policy = merchantPolicies[msg.sender];

        _initializePolicyIfNeeded(policy);
        _syncDailyUsage(policy);

        policy.maxInvoiceAmount = maxInvoiceAmount;
        policy.dailyInvoiceValueLimit = dailyInvoiceValueLimit;
        policy.dailyInvoiceCountLimit = dailyInvoiceCountLimit;

        emit MerchantPolicyUpdated(msg.sender, maxInvoiceAmount, dailyInvoiceValueLimit, dailyInvoiceCountLimit);
    }

    /// @notice Returns the issuance policy and daily usage of a merchant.
    /// @dev
    /// - Returns default limits if the merchant has not configured a policy.
    /// - Returns zero daily usage if the stored counters belong to an earlier UTC day.
    /// - This function does not modify stored policy state.
    /// @param merchant Address of the merchant whose policy is requested.
    /// @return policy Merchant policy and daily usage information.
    function getMerchantPolicy(address merchant) external view returns (MerchantPolicy memory policy) {
        policy = merchantPolicies[merchant];

        // Return defaults for merchants who have not configured a policy.
        if (!policy.configured) {
            policy.maxInvoiceAmount = DEFAULT_MAX_INVOICE_AMOUNT;
            policy.dailyInvoiceValueLimit = DEFAULT_DAILY_VALUE_LIMIT;
            policy.dailyInvoiceCountLimit = DEFAULT_DAILY_COUNT_LIMIT;
            policy.currentDay = block.timestamp / 1 days;
            return policy;
        }

        // Present zero usage if the stored counters belong to an earlier day.
        if (policy.currentDay != block.timestamp / 1 days) {
            policy.currentDay = block.timestamp / 1 days;
            policy.dailyInvoiceValue = 0;
            policy.dailyInvoiceCount = 0;
        }
    }

    // --------------------------------------------------
    // POLICY ENFORCEMENT
    // --------------------------------------------------

    /// @dev Enforces the merchant's invoice issuance limits and records usage.
    /// @dev Usage updates are reverted automatically if the surrounding transaction fails.
    /// @param merchant Address whose policy is enforced.
    /// @param amount Amount of the invoice being created.
    function _enforceAndRecordInvoiceUsage(address merchant, uint256 amount) internal {
        MerchantPolicy storage policy = merchantPolicies[merchant];

        _initializePolicyIfNeeded(policy);
        _syncDailyUsage(policy);

        if (amount > policy.maxInvoiceAmount) {
            revert InvoiceAmountExceedsLimit();
        }

        if (policy.dailyInvoiceCount >= policy.dailyInvoiceCountLimit) {
            revert DailyInvoiceCountLimitExceeded();
        }

        // Avoid subtraction underflow if the merchant lowered their limit
        // below the amount already created today.
        if (
            policy.dailyInvoiceValue > policy.dailyInvoiceValueLimit
                || amount > policy.dailyInvoiceValueLimit - policy.dailyInvoiceValue
        ) {
            revert DailyInvoiceValueLimitExceeded();
        }

        // Record usage before invoice creation.
        // If creation fails, the entire transaction (including these updates)
        // reverts atomically.
        policy.dailyInvoiceValue += amount;
        policy.dailyInvoiceCount += 1;
    }

    /// @dev Initializes a merchant's policy with default limits if not configured.
    /// @param policy Storage reference to the merchant's policy.
    function _initializePolicyIfNeeded(MerchantPolicy storage policy) internal {
        if (!policy.configured) {
            policy.maxInvoiceAmount = DEFAULT_MAX_INVOICE_AMOUNT;
            policy.dailyInvoiceValueLimit = DEFAULT_DAILY_VALUE_LIMIT;
            policy.dailyInvoiceCountLimit = DEFAULT_DAILY_COUNT_LIMIT;
            policy.currentDay = block.timestamp / 1 days;
            policy.configured = true;
        }
    }

    /// @dev Resets daily usage counters when the UTC day changes.
    /// @param policy Storage reference to the merchant's policy.
    function _syncDailyUsage(MerchantPolicy storage policy) internal {
        uint256 today = block.timestamp / 1 days;

        if (policy.currentDay != today) {
            policy.currentDay = today;
            policy.dailyInvoiceValue = 0;
            policy.dailyInvoiceCount = 0;
        }
    }

    /// @notice Pays a pending invoice using the configured ERC20 payment token.
    /// @dev
    /// - The caller must approve this contract to spend the invoice amount first.
    /// - Payment is transferred directly from the customer to the merchant.
    /// - The merchant cannot pay their own invoice.
    /// - The invoice state is updated before the external token transfer.
    /// - Reentrancy protection is enabled for this function.
    /// - The due date does not prevent payment after or before that date.
    /// @param invoiceId Identifier of the invoice to pay.
    function payInvoice(uint256 invoiceId) external nonReentrant {
        Invoice storage invoice = invoices[invoiceId];

        if (invoice.id == 0) {
            revert InvoiceNotFound();
        }

        if (invoice.status != InvoiceStatus.Pending) {
            revert InvoiceNotPending();
        }

        if (msg.sender == invoice.merchant) {
            revert SelfPaymentNotAllowed();
        }

        // Update state before the external token call.
        invoice.status = InvoiceStatus.Paid;
        invoice.payer = msg.sender;

        // Transfer directly from customer to merchant.
        PAYMENT_TOKEN.safeTransferFrom(msg.sender, invoice.merchant, invoice.amount);

        emit InvoicePaid(invoiceId, invoice.merchant, msg.sender, invoice.amount);
    }

    /// @notice Cancels a pending invoice.
    /// @dev Only the merchant who created the invoice can cancel it.
    ///      Paid and already cancelled invoices cannot be cancelled.
    /// @param invoiceId Identifier of the invoice to cancel.
    function cancelInvoice(uint256 invoiceId) external {
        Invoice storage invoice = invoices[invoiceId];

        if (invoice.id == 0) {
            revert InvoiceNotFound();
        }

        if (msg.sender != invoice.merchant) {
            revert NotInvoiceMerchant();
        }

        if (invoice.status != InvoiceStatus.Pending) {
            revert InvoiceNotPending();
        }

        invoice.status = InvoiceStatus.Cancelled;

        emit InvoiceCancelled(invoiceId, msg.sender);
    }

    /// @notice Returns the complete details of an existing invoice.
    /// @param invoiceId Identifier of the invoice to retrieve.
    /// @return Invoice data including merchant, amount, due date, payer, and status.
    function getInvoice(uint256 invoiceId) external view returns (Invoice memory) {
        if (invoices[invoiceId].id == 0) {
            revert InvoiceNotFound();
        }

        return invoices[invoiceId];
    }

    /// @notice Returns the total number of invoices created.
    /// @return Total invoice count across all merchants.
    function getInvoiceCount() external view returns (uint256) {
        return invoiceCount;
    }
}
