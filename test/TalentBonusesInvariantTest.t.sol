// SPDX-License-Identifier: LGPL-3.0-only
pragma solidity 0.8.24;

import { Test } from "forge-std/Test.sol";
import { TalentBonuses } from "../src/TalentBonuses.sol";
import { RoleRegistry } from "../src/RoleRegistry.sol";
import { HackToken } from "../src/HackTokenERC20.sol";

/// @dev Handler de la invariante: dos sponsors aportan a tres proyectos que
/// comparten el saldo del contrato, el enforcer reparte, pasa el tiempo y los
/// sponsors piden reembolsos, en cualquier orden.
contract TalentBonusesProjectHandler is Test {
    TalentBonuses public bonuses;
    HackToken public token;
    address public talent = makeAddr("talent");
    address[] public sponsors;
    bytes32[] public projects;

    /// @dev Repartos que salieron adelante sobre un proyecto ya cerrado.
    uint256 public distributionsAfterClose;

    /// @dev Llamadas que salieron adelante, para comprobar que la
    /// secuencia llega a aportar, repartir y reembolsar.
    uint256 public fundings;
    uint256 public distributions;
    uint256 public refunds;

    constructor() {
        token = new HackToken(address(this));
        RoleRegistry registry = new RoleRegistry();
        registry.grantRole(registry.REGISTRAR_ROLE(), address(this));

        bonuses = new TalentBonuses(address(token), makeAddr("pool"), address(registry));

        address educator = makeAddr("educator");
        address recruiter = makeAddr("recruiter");
        registry.registerRole(educator, RoleRegistry.BusinessRole.Educator);
        registry.registerRole(recruiter, RoleRegistry.BusinessRole.Recruiter);
        sponsors.push(educator);
        sponsors.push(recruiter);

        for (uint256 i = 0; i < sponsors.length; i++) {
            token.mintTokens(sponsors[i], 10_000_000 ether);
            vm.prank(sponsors[i]);
            token.approve(address(bonuses), type(uint256).max);
        }

        for (uint256 i = 0; i < 3; i++) {
            projects.push(keccak256(abi.encode("project", i)));
        }
    }

    function projectCount() external view returns (uint256) {
        return projects.length;
    }

    function fund(uint256 projectSeed_, uint256 sponsorSeed_, bool bigTier_) external {
        bytes32 projectId = projects[projectSeed_ % projects.length];
        uint256 deadline = bonuses.projectFundingDeadline(projectId);
        if (deadline != 0 && block.timestamp >= deadline) return;

        uint256 amount = bigTier_ ? bonuses.FUNDING_TIER_2() : bonuses.FUNDING_TIER_1();
        vm.prank(sponsors[sponsorSeed_ % sponsors.length]);
        bonuses.fundProject(projectId, amount);
        fundings++;
    }

    /// @dev El importe se elige sobre lo aportado menos lo distribuido, sin
    /// mirar los reembolsos, para que tambien se intente repartir en un
    /// proyecto cerrado.
    function distribute(uint256 projectSeed_, uint256 amountSeed_) external {
        bytes32 projectId = projects[projectSeed_ % projects.length];
        uint256 undistributed = bonuses.projectFundedAmount(projectId) - bonuses.projectDistributedAmount(projectId);
        if (undistributed == 0) return;

        address[] memory talents = new address[](1);
        talents[0] = talent;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = bound(amountSeed_, 1, undistributed);

        bool wasClosed = bonuses.projectClosed(projectId);
        try bonuses.distributeToTalents(projectId, talents, amounts) {
            distributions++;
            if (wasClosed) distributionsAfterClose++;
        } catch { }
    }

    function refund(uint256 projectSeed_, uint256 sponsorSeed_) external {
        bytes32 projectId = projects[projectSeed_ % projects.length];
        vm.prank(sponsors[sponsorSeed_ % sponsors.length]);
        try bonuses.refundContribution(projectId) {
            refunds++;
        } catch { }
    }

    function warp(uint256 seconds_) external {
        vm.warp(block.timestamp + bound(seconds_, 1 hours, 40 days));
    }
}

/// @dev Invariantes de HC-SRC-009 sobre la contabilidad de proyectos de
/// TalentBonuses.
contract TalentBonusesInvariantTest is Test {
    TalentBonusesProjectHandler handler;
    TalentBonuses bonuses;

    function setUp() public {
        handler = new TalentBonusesProjectHandler();
        bonuses = handler.bonuses();
        targetContract(address(handler));
    }

    /// @dev El saldo del contrato es exactamente la suma de lo que cada
    /// proyecto tiene pendiente: ningun proyecto gasta tokens de otro.
    function invariant_BalanceEqualsTheProjectsOutstandingAmounts() public view {
        uint256 outstanding;
        for (uint256 i = 0; i < handler.projectCount(); i++) {
            (, , uint256 remaining, ) = bonuses.getProjectFunding(handler.projects(i));
            outstanding += remaining;
        }
        assertEq(handler.token().balanceOf(address(bonuses)), outstanding, "balance must equal what projects still hold");
    }

    /// @dev Lo distribuido mas lo reembolsado nunca supera lo aportado.
    function invariant_NoProjectPaysOutMoreThanItReceived() public view {
        for (uint256 i = 0; i < handler.projectCount(); i++) {
            bytes32 projectId = handler.projects(i);
            assertLe(
                bonuses.projectDistributedAmount(projectId) + bonuses.projectRefundedAmount(projectId),
                bonuses.projectFundedAmount(projectId),
                "a project cannot pay out more than it was funded"
            );
        }
    }

    /// @dev Un proyecto cerrado por un reembolso no vuelve a repartir.
    function invariant_ClosedProjectsNeverDistribute() public view {
        assertEq(handler.distributionsAfterClose(), 0, "a closed project must not distribute");
    }
}
