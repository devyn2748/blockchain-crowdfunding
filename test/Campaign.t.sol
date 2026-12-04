// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "../src/compaign.sol";

contract CampaignTest is Test {
    Campaign_funds campaign;

    uint256 auditorKey = 0xA11CE;
    address auditor;
    address payable organizer = payable(address(0xDAD));
    address donor1 = address(0xD1);
    address donor2 = address(0xD2);
    address stranger = address(0xBAD);

    bytes32 receiptHash = keccak256("whiteboard receipt, $100");

    function setUp() public {
        auditor = vm.addr(auditorKey);
        campaign = new Campaign_funds(auditor, organizer, "Daycare equipment", 10 ether, 7 days);
        vm.deal(donor1, 100 ether);
        vm.deal(donor2, 100 ether);
    }

    // ---------- helpers ----------

    function _sign(uint256 key, uint256 id) internal view returns (bytes memory) {
        bytes32 digest = campaign.approvalDigest(id);
        bytes32 ethSigned = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", digest));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, ethSigned);
        return abi.encodePacked(r, s, v);
    }

    function _fundAndRequest(uint256 amount) internal returns (uint256 id) {
        vm.prank(donor1);
        campaign.donate{value: 6 ether}();
        vm.prank(donor2);
        campaign.donate{value: 4 ether}();
        vm.prank(organizer);
        id = campaign.requestPayout(amount, receiptHash, "Whiteboard for classroom");
    }

    // ---------- setup checks ----------

    function test_ConstructorRejectsZeroAuditor() public {
        vm.expectRevert("invalid address");
        new Campaign_funds(address(0), organizer, "x", 1 ether, 1 days);
    }

    function test_ConstructorRejectsAuditorAsOrganizer() public {
        vm.expectRevert("auditor must be independent");
        new Campaign_funds(organizer, organizer, "x", 1 ether, 1 days);
    }

    // ---------- donations ----------

    function test_DonateRecordsAmountAndDonor() public {
        vm.prank(donor1);
        campaign.donate{value: 2 ether}();
        assertEq(campaign.donations(donor1), 2 ether);
        assertEq(campaign.totalRaised(), 2 ether);
        assertEq(campaign.getBalance(), 2 ether);
        assertEq(campaign.donorCount(), 1);
    }

    function test_DonateZeroReverts() public {
        vm.prank(donor1);
        vm.expectRevert("Send amount greater than 0");
        campaign.donate{value: 0}();
    }

    function test_DonateAfterDeadlineReverts() public {
        vm.warp(block.timestamp + 8 days);
        vm.prank(donor1);
        vm.expectRevert("Campaign has ended");
        campaign.donate{value: 1 ether}();
    }

    // ---------- full happy path: donate, request, approve, release ----------

    function test_FullReimbursementFlow() public {
        uint256 id = _fundAndRequest(1 ether);
        bytes memory sig = _sign(auditorKey, id);
        vm.prank(auditor);
        campaign.approveRequest(id, sig);

        uint256 before = organizer.balance;
        vm.prank(auditor);
        campaign.releaseFunds(id);

        assertEq(organizer.balance - before, 1 ether);
        assertEq(campaign.totalReleased(), 1 ether);
        assertEq(campaign.getBalance(), 9 ether);
        assertEq(uint256(campaign.getRequest(id).status), uint256(Campaign_funds.Status.Paid));
        assertEq(campaign.getRequest(id).invoiceHash, receiptHash);
    }

    // ---------- access control ----------

    function test_OnlyOrganizerCanRequest() public {
        vm.prank(donor1);
        campaign.donate{value: 1 ether}();
        vm.prank(stranger);
        vm.expectRevert("Caller must be the organizer");
        campaign.requestPayout(1 ether, receiptHash, "x");
    }

    function test_OnlyAuditorCanApprove() public {
        uint256 id = _fundAndRequest(1 ether);
        bytes memory sig = _sign(auditorKey, id);
        vm.prank(organizer);
        vm.expectRevert("Caller must be an approved auditor");
        campaign.approveRequest(id, sig);
    }

    function test_OnlyAuditorCanRelease() public {
        uint256 id = _fundAndRequest(1 ether);
        bytes memory sig = _sign(auditorKey, id);
        vm.prank(auditor);
        campaign.approveRequest(id, sig);
        vm.prank(organizer);
        vm.expectRevert("Caller must be an approved auditor");
        campaign.releaseFunds(id);
    }

    function test_OnlyAuditorCanReject() public {
        uint256 id = _fundAndRequest(1 ether);
        vm.prank(stranger);
        vm.expectRevert("Caller must be an approved auditor");
        campaign.rejectRequest(id);
    }

    // ---------- request rules ----------

    function test_RequestMoreThanBalanceReverts() public {
        _fundAndRequest(1 ether);
        vm.prank(organizer);
        vm.expectRevert("Not enough funds in campaign");
        campaign.requestPayout(50 ether, receiptHash, "too much");
    }

    function test_RequestWithoutReceiptHashReverts() public {
        vm.prank(donor1);
        campaign.donate{value: 1 ether}();
        vm.prank(organizer);
        vm.expectRevert("Invoice hash required");
        campaign.requestPayout(1 ether, bytes32(0), "no receipt");
    }

    // ---------- digital signatures ----------

    function test_SignatureFromWrongKeyReverts() public {
        uint256 id = _fundAndRequest(1 ether);
        bytes memory forged = _sign(0xBEEF, id);
        vm.prank(auditor);
        vm.expectRevert("Invalid auditor signature");
        campaign.approveRequest(id, forged);
    }

    function test_SignatureForOtherRequestCannotBeReused() public {
        uint256 id0 = _fundAndRequest(1 ether);
        vm.prank(organizer);
        uint256 id1 = campaign.requestPayout(2 ether, keccak256("other receipt"), "Second item");
        bytes memory sigFor0 = _sign(auditorKey, id0);
        vm.prank(auditor);
        vm.expectRevert("Invalid auditor signature");
        campaign.approveRequest(id1, sigFor0);
    }

    function test_BadSignatureLengthReverts() public {
        uint256 id = _fundAndRequest(1 ether);
        vm.prank(auditor);
        vm.expectRevert("Bad signature length");
        campaign.approveRequest(id, hex"1234");
    }

    function test_SignatureStoredOnChainAndRecoverable() public {
        uint256 id = _fundAndRequest(1 ether);
        bytes memory sig = _sign(auditorKey, id);
        vm.prank(auditor);
        campaign.approveRequest(id, sig);
        bytes memory stored = campaign.approvalSignatures(id);
        assertEq(keccak256(stored), keccak256(sig));
        bytes32 ethSigned = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", campaign.approvalDigest(id)));
        assertEq(campaign.recoverSigner(ethSigned, stored), auditor);
    }

    // ---------- status edge cases ----------

    function test_CannotReleaseUnapproved() public {
        uint256 id = _fundAndRequest(1 ether);
        vm.prank(auditor);
        vm.expectRevert("Request not approved");
        campaign.releaseFunds(id);
    }

    function test_CannotReleaseTwice() public {
        uint256 id = _fundAndRequest(1 ether);
        vm.startPrank(auditor);
        campaign.approveRequest(id, _sign(auditorKey, id));
        campaign.releaseFunds(id);
        vm.expectRevert("Request not approved");
        campaign.releaseFunds(id);
        vm.stopPrank();
    }

    function test_RejectedRequestCannotBeApprovedOrPaid() public {
        uint256 id = _fundAndRequest(1 ether);
        bytes memory sig = _sign(auditorKey, id);
        vm.startPrank(auditor);
        campaign.rejectRequest(id);
        vm.expectRevert("Request not pending");
        campaign.approveRequest(id, sig);
        vm.expectRevert("Request not approved");
        campaign.releaseFunds(id);
        vm.stopPrank();
    }

    function test_UnknownRequestReverts() public {
        vm.prank(auditor);
        vm.expectRevert("No such request");
        campaign.releaseFunds(99);
    }

    // ---------- refunds (stuck funds fallback) ----------

    function test_CannotOpenRefundsBeforeDeadline() public {
        _fundAndRequest(1 ether);
        vm.prank(auditor);
        vm.expectRevert("Campaign still running");
        campaign.enableRefunds();
    }

    function test_StrangerCannotOpenRefundsWhenGoalMet() public {
        _fundAndRequest(1 ether); // 10 ether raised = goal met
        vm.warp(block.timestamp + 8 days);
        vm.prank(stranger);
        vm.expectRevert("Only the auditor can open refunds");
        campaign.enableRefunds();
    }

    function test_AuditorRefundsUnspentFundsProRata() public {
        uint256 id = _fundAndRequest(2 ether); // donor1 6, donor2 4
        vm.startPrank(auditor);
        campaign.approveRequest(id, _sign(auditorKey, id));
        campaign.releaseFunds(id); // 8 ether left
        vm.warp(block.timestamp + 8 days);
        campaign.enableRefunds();
        vm.stopPrank();

        uint256 b1 = donor1.balance;
        vm.prank(donor1);
        campaign.refund();
        assertEq(donor1.balance - b1, 4.8 ether); // 6/10 of 8

        uint256 b2 = donor2.balance;
        vm.prank(donor2);
        campaign.refund();
        assertEq(donor2.balance - b2, 3.2 ether); // 4/10 of 8
        assertEq(campaign.getBalance(), 0);
    }

    function test_AnyoneCanOpenRefundsIfGoalMissed() public {
        vm.prank(donor1);
        campaign.donate{value: 3 ether}();
        vm.warp(block.timestamp + 8 days);
        vm.prank(stranger);
        campaign.enableRefunds();
        uint256 b = donor1.balance;
        vm.prank(donor1);
        campaign.refund();
        assertEq(donor1.balance - b, 3 ether);
    }

    function test_CannotRefundTwice() public {
        vm.prank(donor1);
        campaign.donate{value: 3 ether}();
        vm.warp(block.timestamp + 8 days);
        campaign.enableRefunds();
        vm.startPrank(donor1);
        campaign.refund();
        vm.expectRevert("Nothing to refund");
        campaign.refund();
        vm.stopPrank();
    }

    function test_NoPayoutsAfterRefundsOpen() public {
        uint256 id = _fundAndRequest(1 ether);
        vm.startPrank(auditor);
        campaign.approveRequest(id, _sign(auditorKey, id));
        vm.warp(block.timestamp + 8 days);
        campaign.enableRefunds();
        vm.expectRevert("Campaign closed for refunds");
        campaign.releaseFunds(id);
        vm.stopPrank();
    }

    // ---------- hash-linked audit log ----------

    function test_AuditLogChainsAndVerifies() public {
        uint256 id = _fundAndRequest(1 ether);
        vm.startPrank(auditor);
        campaign.approveRequest(id, _sign(auditorKey, id));
        campaign.releaseFunds(id);
        vm.stopPrank();

        assertEq(campaign.auditLogLength(), 5); // 2 donations, request, approve, release
        assertTrue(campaign.verifyAuditLog());

        (,,,,, bytes32 prev0,) = campaign.auditLog(0);
        (,,,,,, bytes32 hash0) = campaign.auditLog(0);
        (,,,,, bytes32 prev1,) = campaign.auditLog(1);
        assertEq(prev0, bytes32(0)); // genesis
        assertEq(prev1, hash0); // each entry points at the one before
    }

    function test_TamperedAuditLogFailsVerification() public {
        _fundAndRequest(1 ether);
        assertTrue(campaign.verifyAuditLog());
        // auditLog is slot-based storage; overwrite the amount of entry 0 directly to simulate tampering
        bytes32 arraySlot = keccak256(abi.encode(_auditLogSlot()));
        bytes32 amountSlot = bytes32(uint256(arraySlot) + 1); // struct field 2 (amount) sits in the 2nd slot
        vm.store(address(campaign), amountSlot, bytes32(uint256(999 ether)));
        assertFalse(campaign.verifyAuditLog());
    }

    function _auditLogSlot() internal view returns (uint256 slot) {
        // find the auditLog array slot by matching its length
        uint256 len = campaign.auditLogLength();
        for (uint256 i = 0; i < 40; i++) {
            if (uint256(vm.load(address(campaign), bytes32(i))) == len) {
                bytes32 a = keccak256(abi.encode(i));
                // first entry's action byte + actor live in slot a; action 1 = donate
                if (uint8(uint256(vm.load(address(campaign), a))) == 1) return i;
            }
        }
        revert("slot not found");
    }

    // ---------- fuzz ----------

    function testFuzz_DonationsAddUp(uint96 a, uint96 b) public {
        vm.assume(a > 0 && b > 0);
        vm.deal(donor1, a);
        vm.deal(donor2, b);
        vm.prank(donor1);
        campaign.donate{value: a}();
        vm.prank(donor2);
        campaign.donate{value: b}();
        assertEq(campaign.totalRaised(), uint256(a) + uint256(b));
        assertEq(campaign.getBalance(), uint256(a) + uint256(b));
    }
}
