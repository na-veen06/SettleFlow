// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {InvoicePayment} from "../src/InvoicePayment.sol";
import {MockTUSD8} from "./mocks/MockUSDC.sol";

contract InvoicePaymentTest is Test {
    InvoicePayment public invoicePayment;
    MockTUSD8 public token;

    address public merchant = makeAddr("merchant");
    address public customer = makeAddr("customer");

    uint256 public constant INVOICE_AMOUNT = 25 * 10 ** 6;

    function setUp() public {
        token = new MockTUSD8();
        invoicePayment = new InvoicePayment(address(token));
    }

    // Tests for createInvoice function

    function test_CreateInvoice() public {
        vm.prank(merchant);

        uint256 invoiceId = invoicePayment.createInvoice(INVOICE_AMOUNT, block.timestamp + 7 days);

        InvoicePayment.Invoice memory invoice = invoicePayment.getInvoice(invoiceId);

        assertEq(invoiceId, 1);
        assertEq(invoice.merchant, merchant);
        assertEq(invoice.amount, INVOICE_AMOUNT);
        assertEq(invoice.dueDate, block.timestamp + 7 days);
        assertEq(invoice.payer, address(0));
        assertEq(uint256(invoice.status), uint256(InvoicePayment.InvoiceStatus.Pending));
    }

    function test_InvoiceIdsIncrement() public {
        vm.startPrank(merchant);

        uint256 firstId = invoicePayment.createInvoice(INVOICE_AMOUNT, 0);

        uint256 secondId = invoicePayment.createInvoice(INVOICE_AMOUNT * 2, 0);

        vm.stopPrank();

        assertEq(firstId, 1);
        assertEq(secondId, 2);
        assertEq(invoicePayment.getInvoiceCount(), 2);
    }

    function test_RevertWhenAmountIsZero() public {
        vm.prank(merchant);

        vm.expectRevert(InvoicePayment.InvalidAmount.selector);

        invoicePayment.createInvoice(0, 0);
    }

    function test_RevertWhenDueDateIsInPast() public {
        vm.warp(100 days);

        vm.prank(merchant);

        vm.expectRevert(InvoicePayment.InvalidDueDate.selector);

        invoicePayment.createInvoice(INVOICE_AMOUNT, block.timestamp - 1);
    }

    function test_RevertWhenPaymentTokenAddressIsZero() public {
        vm.expectRevert(InvoicePayment.InvalidTokenAddress.selector);
        new InvoicePayment(address(0));
    }

    // Tests for payInvoice function

    function test_PayInvoice() public {
        // 1. Merchant creates an invoice.
        vm.prank(merchant);

        uint256 invoiceId = invoicePayment.createInvoice(INVOICE_AMOUNT, 0);

        // 2. Give customer 100 mock tUSD8.
        token.mint(customer, 100 * 10 ** 6);

        // 3. Customer approves SettleFlow to spend 25 tUSD8.
        vm.prank(customer);
        token.approve(address(invoicePayment), INVOICE_AMOUNT);

        // 4. Customer pays the invoice.
        vm.prank(customer);
        invoicePayment.payInvoice(invoiceId);

        // 5. Verify token balances.
        assertEq(token.balanceOf(customer), 75 * 10 ** 6);

        assertEq(token.balanceOf(merchant), INVOICE_AMOUNT);

        // 6. Verify invoice state.
        InvoicePayment.Invoice memory invoice = invoicePayment.getInvoice(invoiceId);

        assertEq(invoice.payer, customer);

        assertEq(uint256(invoice.status), uint256(InvoicePayment.InvoiceStatus.Paid));
    }

    function test_RevertWhenPaymentHasNoAllowance() public {
        vm.prank(merchant);
        uint256 invoiceId = invoicePayment.createInvoice(INVOICE_AMOUNT, 0);

        token.mint(customer, 100 * 10 ** 6);

        vm.prank(customer);
        vm.expectRevert();

        invoicePayment.payInvoice(invoiceId);
    }

    function test_RevertWhenPaymentBalanceIsInsufficient() public {
        vm.prank(merchant);
        uint256 invoiceId = invoicePayment.createInvoice(INVOICE_AMOUNT, 0);

        // Customer receives only 10 tUSD8.
        token.mint(customer, 10 * 10 ** 6);

        // Customer approves 25 tUSD8.
        vm.prank(customer);
        token.approve(address(invoicePayment), INVOICE_AMOUNT);

        // Payment must fail because the balance is insufficient.
        vm.prank(customer);
        vm.expectRevert();

        invoicePayment.payInvoice(invoiceId);
    }

    function test_RevertWhenInvoiceIsPaidTwice() public {
        vm.prank(merchant);
        uint256 invoiceId = invoicePayment.createInvoice(INVOICE_AMOUNT, 0);

        token.mint(customer, 100 * 10 ** 6);

        vm.prank(customer);
        token.approve(address(invoicePayment), 2 * INVOICE_AMOUNT);

        vm.prank(customer);
        invoicePayment.payInvoice(invoiceId);

        vm.prank(customer);
        vm.expectRevert(InvoicePayment.InvoiceNotPending.selector);

        invoicePayment.payInvoice(invoiceId);
    }

    function test_RevertWhenMerchantPaysOwnInvoice() public {
        vm.prank(merchant);
        uint256 invoiceId = invoicePayment.createInvoice(INVOICE_AMOUNT, 0);

        token.mint(merchant, 100 * 10 ** 6);

        vm.prank(merchant);
        token.approve(address(invoicePayment), INVOICE_AMOUNT);

        vm.prank(merchant);
        vm.expectRevert(InvoicePayment.SelfPaymentNotAllowed.selector);

        invoicePayment.payInvoice(invoiceId);
    }

    function test_RevertWhenPayingNonexistentInvoice() public {
        vm.expectRevert(InvoicePayment.InvoiceNotFound.selector);
        invoicePayment.payInvoice(999);
    }

    // Tests for cancelInvoice function

    function test_MerchantCanCancelInvoice() public {
        vm.prank(merchant);
        uint256 invoiceId = invoicePayment.createInvoice(INVOICE_AMOUNT, 0);

        vm.prank(merchant);
        invoicePayment.cancelInvoice(invoiceId);

        InvoicePayment.Invoice memory invoice = invoicePayment.getInvoice(invoiceId);

        assertEq(uint256(invoice.status), uint256(InvoicePayment.InvoiceStatus.Cancelled));
    }

    function test_RevertWhenNonMerchantCancelsInvoice() public {
        vm.prank(merchant);
        uint256 invoiceId = invoicePayment.createInvoice(INVOICE_AMOUNT, 0);

        vm.expectRevert(InvoicePayment.NotInvoiceMerchant.selector);
        vm.prank(customer);
        invoicePayment.cancelInvoice(invoiceId);
    }

    function test_RevertWhenCancellingPaidInvoice() public {
        vm.prank(merchant);
        uint256 invoiceId = invoicePayment.createInvoice(INVOICE_AMOUNT, 0);

        token.mint(customer, INVOICE_AMOUNT);

        vm.prank(customer);
        token.approve(address(invoicePayment), INVOICE_AMOUNT);

        vm.prank(customer);
        invoicePayment.payInvoice(invoiceId);

        vm.expectRevert(InvoicePayment.InvoiceNotPending.selector);
        vm.prank(merchant);
        invoicePayment.cancelInvoice(invoiceId);
    }

    function test_RevertWhenPayingCancelledInvoice() public {
        vm.prank(merchant);
        uint256 invoiceId = invoicePayment.createInvoice(INVOICE_AMOUNT, 0);

        vm.prank(merchant);
        invoicePayment.cancelInvoice(invoiceId);

        token.mint(customer, INVOICE_AMOUNT);

        vm.prank(customer);
        token.approve(address(invoicePayment), INVOICE_AMOUNT);

        vm.expectRevert(InvoicePayment.InvoiceNotPending.selector);
        vm.prank(customer);
        invoicePayment.payInvoice(invoiceId);
    }

    function test_RevertWhenInvoiceDoesNotExist() public {
        vm.expectRevert(InvoicePayment.InvoiceNotFound.selector);

        invoicePayment.getInvoice(999);
    }

    function test_OverdueInvoiceCanStillBePaid() public {
        // Merchant creates an invoice due in one day.
        vm.prank(merchant);
        uint256 invoiceId = invoicePayment.createInvoice(INVOICE_AMOUNT, block.timestamp + 1 days);

        // Move blockchain time forward by two days.
        vm.warp(block.timestamp + 2 days);

        token.mint(customer, INVOICE_AMOUNT);

        vm.prank(customer);
        token.approve(address(invoicePayment), INVOICE_AMOUNT);

        // Customer can still pay the overdue invoice.
        vm.prank(customer);
        invoicePayment.payInvoice(invoiceId);

        InvoicePayment.Invoice memory invoice = invoicePayment.getInvoice(invoiceId);

        assertEq(uint256(invoice.status), uint256(InvoicePayment.InvoiceStatus.Paid));
    }

    function test_RevertWhenCancellingNonexistentInvoice() public {
        vm.expectRevert(InvoicePayment.InvoiceNotFound.selector);
        invoicePayment.cancelInvoice(999);
    }

    // Tests for merchant policy limits

    function test_DefaultMerchantPolicy() public view {
        InvoicePayment.MerchantPolicy memory policy = invoicePayment.getMerchantPolicy(merchant);

        assertEq(policy.maxInvoiceAmount, 1_000 * 10 ** 6);

        assertEq(policy.dailyInvoiceValueLimit, 10_000 * 10 ** 6);

        assertEq(policy.dailyInvoiceCountLimit, 100);
    }

    function test_CreateInvoiceAtMaximumAllowedAmount() public {
        vm.prank(merchant);

        uint256 invoiceId = invoicePayment.createInvoice(1_000 * 10 ** 6, 0);

        assertEq(invoiceId, 1);
    }

    function test_RevertWhenInvoiceAmountExceedsDefaultLimit() public {
        vm.prank(merchant);

        vm.expectRevert(InvoicePayment.InvoiceAmountExceedsLimit.selector);

        invoicePayment.createInvoice(1_000 * 10 ** 6 + 1, 0);
    }

    function test_DailyInvoiceValueLimit() public {
        vm.startPrank(merchant);

        // Create 10 invoices of 1,000 tUSD8 each.
        // Total daily value = 10,000 tUSD8.
        for (uint256 i = 0; i < 10; i++) {
            invoicePayment.createInvoice(1_000 * 10 ** 6, 0);
        }

        // The next invoice must exceed the daily value limit.
        vm.expectRevert(InvoicePayment.DailyInvoiceValueLimitExceeded.selector);

        invoicePayment.createInvoice(1 * 10 ** 6, 0);

        vm.stopPrank();
    }

    function test_DailyInvoiceCountLimit() public {
        vm.startPrank(merchant);

        // Create 100 invoices within the daily count limit.
        for (uint256 i = 0; i < 100; i++) {
            invoicePayment.createInvoice(1, 0);
        }

        vm.expectRevert(InvoicePayment.DailyInvoiceCountLimitExceeded.selector);

        invoicePayment.createInvoice(1, 0);

        vm.stopPrank();
    }

    function test_DailyLimitsResetAtNextUtcDay() public {
        vm.startPrank(merchant);

        // Use part of today's allowance.
        invoicePayment.createInvoice(1_000 * 10 ** 6, 0);

        // Move to the next UTC day boundary.
        uint256 nextDay = ((block.timestamp / 1 days) + 1) * 1 days;

        vm.warp(nextDay);

        InvoicePayment.MerchantPolicy memory policy = invoicePayment.getMerchantPolicy(merchant);

        assertEq(policy.dailyInvoiceValue, 0);
        assertEq(policy.dailyInvoiceCount, 0);

        // The merchant can create invoices again.
        invoicePayment.createInvoice(1_000 * 10 ** 6, 0);

        vm.stopPrank();
    }

    function test_MerchantCanConfigureOwnPolicy() public {
        vm.prank(merchant);

        invoicePayment.setMerchantPolicy(100 * 10 ** 6, 500 * 10 ** 6, 5);

        InvoicePayment.MerchantPolicy memory policy = invoicePayment.getMerchantPolicy(merchant);

        assertEq(policy.maxInvoiceAmount, 100 * 10 ** 6);
        assertEq(policy.dailyInvoiceValueLimit, 500 * 10 ** 6);
        assertEq(policy.dailyInvoiceCountLimit, 5);

        vm.prank(merchant);

        invoicePayment.createInvoice(100 * 10 ** 6, 0);
    }

    function test_MerchantPoliciesAreIsolated() public {
        address anotherMerchant = makeAddr("anotherMerchant");

        vm.prank(merchant);

        invoicePayment.setMerchantPolicy(100 * 10 ** 6, 500 * 10 ** 6, 5);

        InvoicePayment.MerchantPolicy memory merchantPolicy = invoicePayment.getMerchantPolicy(merchant);

        InvoicePayment.MerchantPolicy memory anotherPolicy = invoicePayment.getMerchantPolicy(anotherMerchant);

        assertEq(merchantPolicy.maxInvoiceAmount, 100 * 10 ** 6);

        assertEq(anotherPolicy.maxInvoiceAmount, 1_000 * 10 ** 6);
    }

    function test_RevertWhenPolicyValuesAreZero() public {
        vm.prank(merchant);

        vm.expectRevert(InvoicePayment.InvalidPolicyConfiguration.selector);

        invoicePayment.setMerchantPolicy(0, 500 * 10 ** 6, 5);
    }

    function test_RevertWhenMaxInvoiceExceedsDailyLimit() public {
        vm.prank(merchant);

        vm.expectRevert(InvoicePayment.InvalidPolicyConfiguration.selector);

        invoicePayment.setMerchantPolicy(1_000 * 10 ** 6, 500 * 10 ** 6, 5);
    }

    function test_ChangingPolicyDoesNotResetDailyUsage() public {
        vm.startPrank(merchant);

        // First create an invoice worth 400 tUSD8.
        invoicePayment.createInvoice(400 * 10 ** 6, 0);

        // Lower the daily limit to 500 tUSD8.
        invoicePayment.setMerchantPolicy(500 * 10 ** 6, 500 * 10 ** 6, 10);

        // Only 100 tUSD8 of daily capacity remains.
        vm.expectRevert(InvoicePayment.DailyInvoiceValueLimitExceeded.selector);

        invoicePayment.createInvoice(101 * 10 ** 6, 0);

        vm.stopPrank();
    }

    function test_MerchantCannotChangeAnotherMerchantsPolicy() public {
        vm.prank(merchant);
        invoicePayment.setMerchantPolicy(100 * 10 ** 6, 500 * 10 ** 6, 5);

        address attacker = makeAddr("attacker");

        vm.prank(attacker);
        invoicePayment.setMerchantPolicy(200 * 10 ** 6, 800 * 10 ** 6, 8);

        InvoicePayment.MerchantPolicy memory policy = invoicePayment.getMerchantPolicy(merchant);

        assertEq(policy.maxInvoiceAmount, 100 * 10 ** 6);
        assertEq(policy.dailyInvoiceValueLimit, 500 * 10 ** 6);
        assertEq(policy.dailyInvoiceCountLimit, 5);
    }

    function test_LoweringPolicyPreservesDailyUsage() public {
        vm.startPrank(merchant);

        invoicePayment.createInvoice(400 * 10 ** 6, 0);

        invoicePayment.setMerchantPolicy(300 * 10 ** 6, 500 * 10 ** 6, 10);

        vm.expectRevert(InvoicePayment.DailyInvoiceValueLimitExceeded.selector);

        invoicePayment.createInvoice(101 * 10 ** 6, 0);

        vm.stopPrank();
    }

    function test_BatchCreationRevertsAtomicallyWhenLimitExceeded() public {
        InvoiceBatchExecutor executor = new InvoiceBatchExecutor();

        uint256[] memory amounts = new uint256[](11);

        for (uint256 i = 0; i < 11; i++) {
            amounts[i] = 1_000 * 10 ** 6;
        }

        uint256 initialCount = invoicePayment.getInvoiceCount();

        vm.expectRevert(InvoicePayment.DailyInvoiceValueLimitExceeded.selector);

        vm.prank(merchant);
        executor.executeBatch(invoicePayment, amounts);

        assertEq(invoicePayment.getInvoiceCount(), initialCount);

        InvoicePayment.MerchantPolicy memory policy = invoicePayment.getMerchantPolicy(address(executor));

        assertEq(policy.dailyInvoiceValue, 0);
        assertEq(policy.dailyInvoiceCount, 0);
    }
}

contract InvoiceBatchExecutor {
    function executeBatch(InvoicePayment invoicePayment, uint256[] calldata amounts) external {
        for (uint256 i = 0; i < amounts.length; i++) {
            invoicePayment.createInvoice(amounts[i], 0);
        }
    }
}
