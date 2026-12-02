// SPDX-License-Identifier: LGPL-3.0-only
pragma solidity 0.8.24;

import { Test, Vm } from "forge-std/Test.sol";
import { TalentBonuses } from "../src/TalentBonuses.sol";
import { RoleRegistry } from "../src/RoleRegistry.sol";
import { HackToken } from "../src/HackTokenERC20.sol";

/// @dev HC-SRC-009: un proyecto se cierra con el primer reembolso, lo
/// reembolsado sale de su disponible y un proyecto no puede gastar los
/// tokens de otro.
contract TalentBonusesHCSRC009Test is Test {
    TalentBonuses bonuses;
    RoleRegistry registry;
    HackToken token;

    address EDUCATOR = makeAddr("educator");
    address RECRUITER = makeAddr("recruiter");
    address TALENT = makeAddr("talent");

    bytes32 constant PROJECT_A = keccak256("project-a");
    bytes32 constant PROJECT_B = keccak256("project-b");

    uint256 constant TIER_1 = 1_000 ether;
    uint256 constant TIER_2 = 10_000 ether;

    function setUp() public {
        token = new HackToken(address(this));
        registry = new RoleRegistry();
        registry.grantRole(registry.REGISTRAR_ROLE(), address(this));
        registry.registerRole(EDUCATOR, RoleRegistry.BusinessRole.Educator);
        registry.registerRole(RECRUITER, RoleRegistry.BusinessRole.Recruiter);

        bonuses = new TalentBonuses(address(token), makeAddr("pool"), address(registry));

        token.mintTokens(EDUCATOR, 200_000 ether);
        token.mintTokens(RECRUITER, 200_000 ether);
        vm.prank(EDUCATOR);
        token.approve(address(bonuses), type(uint256).max);
        vm.prank(RECRUITER);
        token.approve(address(bonuses), type(uint256).max);
    }

    function _fund(address sponsor_, bytes32 projectId_, uint256 amount_) internal {
        vm.prank(sponsor_);
        bonuses.fundProject(projectId_, amount_);
    }

    function _refund(address sponsor_, bytes32 projectId_) internal {
        vm.prank(sponsor_);
        bonuses.refundContribution(projectId_);
    }

    function _distribute(bytes32 projectId_, uint256 amount_) internal {
        address[] memory talents = new address[](1);
        talents[0] = TALENT;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount_;
        bonuses.distributeToTalents(projectId_, talents, amounts);
    }

    function _pastDeadline() internal {
        vm.warp(block.timestamp + bonuses.FUNDING_WINDOW() + 1);
    }

    function _remaining(bytes32 projectId_) internal view returns (uint256 remaining) {
        (, , remaining, ) = bonuses.getProjectFunding(projectId_);
    }

    function test_HCSRC009_RefundedProjectCannotDistribute() public {
        _fund(EDUCATOR, PROJECT_A, TIER_1);
        _pastDeadline();
        _refund(EDUCATOR, PROJECT_A);

        vm.expectRevert(TalentBonuses.ProjectIsClosed.selector);
        _distribute(PROJECT_A, 1);
    }

    /// @dev Basta un reembolso para cerrar el proyecto, aunque otro sponsor
    /// todavia no haya pedido el suyo.
    function test_HCSRC009_FirstRefundClosesTheProject() public {
        _fund(EDUCATOR, PROJECT_A, TIER_1);
        _fund(RECRUITER, PROJECT_A, TIER_1);
        _pastDeadline();

        vm.expectEmit(true, false, false, false);
        emit TalentBonuses.ProjectClosed(PROJECT_A);
        _refund(EDUCATOR, PROJECT_A);

        assertTrue(bonuses.projectClosed(PROJECT_A), "the first refund closes the project");
        vm.expectRevert(TalentBonuses.ProjectIsClosed.selector);
        _distribute(PROJECT_A, 1);
    }

    /// @dev El segundo reembolso no vuelve a emitir ProjectClosed.
    function test_HCSRC009_ProjectClosedIsEmittedOnce() public {
        _fund(EDUCATOR, PROJECT_A, TIER_1);
        _fund(RECRUITER, PROJECT_A, TIER_1);
        _pastDeadline();
        _refund(EDUCATOR, PROJECT_A);

        vm.recordLogs();
        _refund(RECRUITER, PROJECT_A);

        bytes32 closedTopic = keccak256("ProjectClosed(bytes32)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(logs[i].topics[0] != closedTopic, "no second ProjectClosed");
        }
    }

    function test_HCSRC009_RefundReducesAvailableBalance() public {
        _fund(EDUCATOR, PROJECT_A, TIER_1);
        _pastDeadline();
        _refund(EDUCATOR, PROJECT_A);

        assertEq(bonuses.projectRefundedAmount(PROJECT_A), TIER_1, "refund is recorded");
        assertEq(_remaining(PROJECT_A), 0, "nothing left to distribute");
    }

    /// @dev El escenario del PoC: A se reembolsa entero y B aporta despues.
    /// A no puede repartir, y B conserva y puede repartir todo lo suyo.
    function test_HCSRC009_OneProjectCannotConsumeAnotherProjectsFunds() public {
        _fund(EDUCATOR, PROJECT_A, TIER_1);
        _pastDeadline();
        _refund(EDUCATOR, PROJECT_A);
        _fund(RECRUITER, PROJECT_B, TIER_1);

        vm.expectRevert(TalentBonuses.ProjectIsClosed.selector);
        _distribute(PROJECT_A, TIER_1);

        assertEq(token.balanceOf(address(bonuses)), TIER_1, "project B's tokens stay in the contract");
        assertEq(_remaining(PROJECT_B), TIER_1, "project B keeps its full amount");

        _distribute(PROJECT_B, TIER_1);
        assertEq(token.balanceOf(TALENT), TIER_1, "project B can still pay out in full");
    }

    /// @dev Pasado el plazo se puede repartir mientras nadie haya pedido el
    /// reembolso. El primer reembolso lo cierra.
    function test_HCSRC009_DistributionAfterDeadlineAllowedUntilFirstRefund() public {
        _fund(EDUCATOR, PROJECT_A, TIER_1);
        _pastDeadline();

        _distribute(PROJECT_A, 400 ether);
        assertEq(token.balanceOf(TALENT), 400 ether, "distribution after the deadline still works");

        _refund(EDUCATOR, PROJECT_A);
        vm.expectRevert(TalentBonuses.ProjectIsClosed.selector);
        _distribute(PROJECT_A, 1);
    }

    /// @dev Con dos sponsors y un reparto parcial previo, cada uno recupera
    /// su parte exacta de lo no repartido, pida el reembolso antes o despues.
    function test_HCSRC009_SponsorsRecoverTheirExactShare() public {
        _fund(EDUCATOR, PROJECT_A, TIER_1);
        _fund(RECRUITER, PROJECT_A, TIER_2);
        _distribute(PROJECT_A, 1_100 ether);
        _pastDeadline();

        uint256 educatorBefore = token.balanceOf(EDUCATOR);
        uint256 recruiterBefore = token.balanceOf(RECRUITER);
        _refund(RECRUITER, PROJECT_A);
        _refund(EDUCATOR, PROJECT_A);

        assertEq(token.balanceOf(EDUCATOR) - educatorBefore, 900 ether, "educator gets 1/11 of 9,900");
        assertEq(token.balanceOf(RECRUITER) - recruiterBefore, 9_000 ether, "recruiter gets 10/11 of 9,900");
        assertEq(bonuses.projectRefundedAmount(PROJECT_A), 9_900 ether);
        assertEq(_remaining(PROJECT_A), 0);
        assertEq(token.balanceOf(address(bonuses)), 0);
    }

    /// @dev Los reembolsos redondean hacia abajo. El resto de unos wei se
    /// queda en el proyecto y el saldo del contrato lo sigue cubriendo.
    function test_HCSRC009_RoundingDustStaysCoveredByTheBalance() public {
        _fund(EDUCATOR, PROJECT_A, TIER_1);
        _fund(RECRUITER, PROJECT_A, TIER_1);
        _distribute(PROJECT_A, 1);
        _pastDeadline();
        _refund(EDUCATOR, PROJECT_A);
        _refund(RECRUITER, PROJECT_A);

        assertEq(_remaining(PROJECT_A), 1, "one wei of rounding is left");
        assertEq(token.balanceOf(address(bonuses)), 1, "and the balance still covers it");
    }

    /// @dev Varios proyectos aportados, repartidos y reembolsados en orden
    /// mezclado: el saldo del contrato es exactamente lo pendiente de todos.
    function test_HCSRC009_TwoProjectsStaySolventInAnyOrder() public {
        _fund(EDUCATOR, PROJECT_A, TIER_2);
        _fund(RECRUITER, PROJECT_B, TIER_1);
        _distribute(PROJECT_B, 250 ether);
        _distribute(PROJECT_A, 3_000 ether);
        _pastDeadline();
        _refund(EDUCATOR, PROJECT_A);
        _distribute(PROJECT_B, 250 ether);

        assertEq(_remaining(PROJECT_A), 0);
        assertEq(_remaining(PROJECT_B), 500 ether);
        assertEq(token.balanceOf(address(bonuses)), _remaining(PROJECT_A) + _remaining(PROJECT_B));
    }
}
