// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// ============================================================
//  完整测试套件
// ============================================================
//
//  测试覆盖了以下学习场景：
//
//  T1  基础设施：Token mint & delegate
//  T2  投票权快照：确认快照机制正确工作
//  T3  完整治理流程：propose → vote → queue → execute
//  T4  安全验证：Quorum 不足时提案被否决
//  T5  安全验证：反对票多数时提案被否决
//  T6  攻击演示：没有快照时闪电贷攻击如何成功（对比）
//  T7  攻击防御：有快照时闪电贷攻击失败
//  T8  Timelock 延迟验证：提前执行应该 revert
//  T9  取消提案流程
//
// ============================================================

import {Test, console} from "forge-std/Test.sol";
import {GovToken}  from "../src/GovToken.sol";
import {Timelock}  from "../src/Timelock.sol";
import {Governor}  from "../src/Governor.sol";
import {Treasury}  from "../src/Treasury.sol";

contract GovernanceTest is Test {
    // ─── 合约 ────────────────────────────────────────────────
    GovToken  token;
    Timelock  timelock;
    Governor  governor;
    Treasury  treasury;

    // ─── 角色 ────────────────────────────────────────────────
    address deployer = makeAddr("deployer");
    address alice    = makeAddr("alice");    // 大股东，支持提案
    address bob      = makeAddr("bob");      // 中等持仓，反对提案
    address charlie  = makeAddr("charlie");  // 小持仓
    address attacker = makeAddr("attacker"); // 攻击者

    // ─── 治理参数 ────────────────────────────────────────────
    uint256 constant VOTING_DELAY  = 1;    // 1 区块后开始投票
    uint256 constant VOTING_PERIOD = 50;   // 投票持续 50 区块
    uint256 constant PROPOSAL_THRESHOLD = 1_000e18;
    uint256 constant QUORUM_NUMERATOR = 4; // 4% Quorum
    uint256 constant TIMELOCK_DELAY = 2 days;

    // ─── setUp ───────────────────────────────────────────────
    function setUp() public {
        vm.startPrank(deployer);

        // 1. 部署 GovToken
        token = new GovToken(deployer);

        // 2. 部署 Timelock
        address[] memory proposers  = new address[](1);
        address[] memory executors  = new address[](1);
        address[] memory cancellers = new address[](1);
        // 暂时把 deployer 设为全部角色，后续 Governor 部署后更新
        proposers[0]  = deployer;
        executors[0]  = deployer;
        cancellers[0] = deployer;
        timelock = new Timelock(TIMELOCK_DELAY, proposers, executors, cancellers);

        // 3. 部署 Governor
        governor = new Governor(
            token,
            timelock,
            VOTING_DELAY,
            VOTING_PERIOD,
            PROPOSAL_THRESHOLD,
            QUORUM_NUMERATOR
        );

        // 4. 部署 Treasury（由 Timelock 控制）
        treasury = new Treasury(address(timelock), deployer);
        vm.deal(address(treasury), 100 ether);

        // 5. 设置 Timelock 角色：Governor 是 proposer 和 executor
        timelock.grantRole(timelock.PROPOSER_ROLE(), address(governor));
        timelock.grantRole(timelock.EXECUTOR_ROLE(), address(governor));

        // 6. 分发代币
        token.mint(alice,   500_000e18);  // alice: 50%
        token.mint(bob,     200_000e18);  // bob: 20%
        token.mint(charlie,  50_000e18);  // charlie: 5%
        // attacker 初始无代币

        vm.stopPrank();

        // 7. 委托投票权（必须！否则 getPastVotes 返回 0）
        vm.prank(alice);
        token.delegate(alice);

        vm.prank(bob);
        token.delegate(bob);

        vm.prank(charlie);
        token.delegate(charlie);

        // 前进一个区块，让 checkpoint 生效
        vm.roll(block.number + 1);
    }

    // ════════════════════════════════════════════════════════
    //  T1：基础设施验证
    // ════════════════════════════════════════════════════════
    function test_T1_TokenAndDelegation() public view {
        // 余额检查
        assertEq(token.balanceOf(alice), 500_000e18);
        assertEq(token.balanceOf(bob),   200_000e18);

        // 投票权检查（委托后）
        assertGt(token.getVotes(alice), 0, "alice should have votes after delegation");
        assertGt(token.getVotes(bob),   0, "bob should have votes after delegation");

        // 历史快照（上一区块）
        uint256 aliceVotes = token.getPastVotes(alice, block.number - 1);
        assertEq(aliceVotes, 500_000e18, "snapshot should match balance");

        console.log("=== T1 passed: Token and delegation work ===");
        console.log("Alice votes:", aliceVotes / 1e18);
    }

    // ════════════════════════════════════════════════════════
    //  T2：快照机制验证
    // ════════════════════════════════════════════════════════
    function test_T2_SnapshotMechanism() public {
        uint256 snapshotBlock = block.number - 1;

        // alice 在快照前的投票权
        uint256 aliceVotesBefore = token.getPastVotes(alice, snapshotBlock);
        assertEq(aliceVotesBefore, 500_000e18);

        // alice 转出代币（快照之后）
        vm.prank(alice);
        token.transfer(bob, 400_000e18);

        // alice 当前余额减少了
        assertEq(token.balanceOf(alice), 100_000e18, "balance should decrease");

        // 但快照的投票权不变！
        uint256 aliceVotesAfter = token.getPastVotes(alice, snapshotBlock);
        assertEq(aliceVotesAfter, 500_000e18, "snapshot must not change after transfer");

        console.log("=== T2 passed: Snapshot unaffected by transfers ===");
        console.log("Alice snapshot votes:", aliceVotesAfter / 1e18);
        console.log("Alice current balance:", token.balanceOf(alice) / 1e18);
    }

    // ════════════════════════════════════════════════════════
    //  T3：完整治理流程
    // ════════════════════════════════════════════════════════
    function test_T3_FullGovernanceFlow() public {
        console.log("\n=== T3: Full governance flow ===");

        // ── Step 1: 构造提案：将 Treasury 手续费从 30 改为 50 ──
        address[] memory targets = new address[](1);
        uint256[] memory values  = new uint256[](1);
        bytes[]   memory calldatas = new bytes[](1);

        targets[0]   = address(treasury);
        values[0]    = 0;
        calldatas[0] = abi.encodeWithSignature("setFeeRate(uint256)", 50);

        string memory description = "Proposal #1: Increase fee rate from 30 to 50 bps";

        // ── Step 2: Alice 发起提案 ──
        vm.prank(alice);
        uint256 proposalId = governor.propose(targets, values, calldatas, description);
        console.log("Proposal created, ID:", proposalId);
        assertEq(uint(governor.state(proposalId)), uint(Governor.ProposalState.Pending));

        // ── Step 3: 前进 votingDelay 区块，进入投票期 ──
        vm.roll(block.number + VOTING_DELAY + 1);
        assertEq(uint(governor.state(proposalId)), uint(Governor.ProposalState.Active));
        console.log("Voting period started, current block:", block.number);

        // ── Step 4: 投票 ──
        vm.prank(alice);
        governor.castVoteWithReason(proposalId, 1, "Good for the protocol");

        vm.prank(bob);
        governor.castVote(proposalId, 0); // Bob 反对

        vm.prank(charlie);
        governor.castVote(proposalId, 2); // Charlie 弃权

        Governor.Proposal memory p = governor.getProposal(proposalId);
        console.log("For votes:",     p.forVotes / 1e18);
        console.log("Against votes:", p.againstVotes / 1e18);
        console.log("Abstain votes:", p.abstainVotes / 1e18);

        // ── Step 5: 前进至投票结束 ──
        vm.roll(block.number + VOTING_PERIOD + 1);
        assertEq(uint(governor.state(proposalId)), uint(Governor.ProposalState.Succeeded));
        console.log("Proposal passed, state: Succeeded");

        // ── Step 6: 进入 Timelock 队列 ──
        governor.queue(proposalId);
        assertEq(uint(governor.state(proposalId)), uint(Governor.ProposalState.Queued));
        console.log("Queued into Timelock");

        // ── Step 7: 等待 Timelock 延迟 ──
        vm.warp(block.timestamp + TIMELOCK_DELAY + 1);

        // ── Step 8: 执行 ──
        governor.execute(proposalId);
        assertEq(uint(governor.state(proposalId)), uint(Governor.ProposalState.Executed));

        // ── 验证：Treasury 手续费已更新 ──
        assertEq(treasury.feeRate(), 50, "Fee rate should be updated to 50");
        console.log("Proposal executed, Treasury feeRate:", treasury.feeRate());
        console.log("=== T3 full flow verified ===");
    }

    // ════════════════════════════════════════════════════════
    //  T4：Quorum 不足 → 提案被否决
    // ════════════════════════════════════════════════════════
    function test_T4_QuorumNotReached() public {
        console.log("\n=== T4: Quorum verification ===");

        // 只有 charlie 投票（5% 持仓），Quorum 要求 4%
        // 总供应 750,000，Quorum = 30,000
        // charlie = 50,000，应该满足？让我们用更少的代币

        // 先 mint 一个 tiny holder，只有 0.1%
        vm.prank(deployer);
        token.mint(makeAddr("tiny"), 750e18); // 0.1%
        address tiny = makeAddr("tiny");
        vm.prank(tiny);
        token.delegate(tiny);
        vm.roll(block.number + 1);

        address[] memory targets   = new address[](1);
        uint256[] memory values    = new uint256[](1);
        bytes[]   memory calldatas = new bytes[](1);
        targets[0]   = address(treasury);
        calldatas[0] = abi.encodeWithSignature("setFeeRate(uint256)", 100);

        vm.prank(alice);
        uint256 pid = governor.propose(targets, values, calldatas, "Low participation test");

        vm.roll(block.number + VOTING_DELAY + 1);

        // 只有 tiny 投票（0.1% < 4% Quorum）
        vm.prank(tiny);
        governor.castVote(pid, 1);

        vm.roll(block.number + VOTING_PERIOD + 1);

        assertEq(
            uint(governor.state(pid)),
            uint(Governor.ProposalState.Defeated),
            "Should be defeated due to quorum"
        );
        console.log("Quorum not reached, proposal correctly defeated");
    }

    // ════════════════════════════════════════════════════════
    //  T5：多数反对 → 提案被否决
    // ════════════════════════════════════════════════════════
    function test_T5_AgainstMajority() public {
        address[] memory targets   = new address[](1);
        uint256[] memory values    = new uint256[](1);
        bytes[]   memory calldatas = new bytes[](1);
        targets[0]   = address(treasury);
        calldatas[0] = abi.encodeWithSignature("setFeeRate(uint256)", 999);

        vm.prank(alice);
        uint256 pid = governor.propose(targets, values, calldatas, "Controversial proposal");

        vm.roll(block.number + VOTING_DELAY + 1);

        // Bob（20%）投反对，Alice（50%）投反对，Charlie（5%）赞成
        vm.prank(alice);
        governor.castVote(pid, 0); // alice 反对自己的提案？作为测试场景

        vm.prank(bob);
        governor.castVote(pid, 0);

        vm.prank(charlie);
        governor.castVote(pid, 1);

        vm.roll(block.number + VOTING_PERIOD + 1);

        assertEq(
            uint(governor.state(pid)),
            uint(Governor.ProposalState.Defeated)
        );
        console.log("=== T5 passed: Majority-against proposal defeated ===");
    }

    // ════════════════════════════════════════════════════════
    //  T6 & T7：闪电贷攻击演示
    // ════════════════════════════════════════════════════════

    // T6：演示没有快照保护时的漏洞原理（注释说明）
    // 这里无法直接演示unicode"没有快照"的情况，因为我们的合约已修复
    // 但我们可以演示攻击者尝试用快照块之后获取的代币投票会失败

    function test_T7_FlashLoanAttackFails() public {
        console.log("\n=== T7: Flash loan attack defense ===");

        // 攻击者在快照前无代币
        assertEq(token.getVotes(attacker), 0, "attacker has no votes initially");

        // 准备提案
        address[] memory targets   = new address[](1);
        uint256[] memory values    = new uint256[](1);
        bytes[]   memory calldatas = new bytes[](1);
        targets[0]   = address(treasury);
        calldatas[0] = abi.encodeWithSignature("setFeeRate(uint256)", 999);

        vm.prank(alice);
        uint256 pid = governor.propose(targets, values, calldatas, "Attack test");

        // 快照区块已确定（propose 时记录的 snapshotBlock）
        Governor.Proposal memory p = governor.getProposal(pid);
        console.log("Snapshot block:", p.snapshotBlock);

        // 投票期开始
        vm.roll(block.number + VOTING_DELAY + 1);

        // 攻击者现在获取大量代币（模拟闪电贷，在快照之后）
        // 注意：setUp 已 mint 750k，MAX_SUPPLY=1,000,000，剩余额度 250k
        vm.prank(deployer);
        token.mint(attacker, 250_000e18);

        vm.prank(attacker);
        token.delegate(attacker); // 委托给自己

        // 但快照是过去的区块，攻击者在那个区块没有代币
        uint256 attackerSnapshotVotes = token.getPastVotes(attacker, p.snapshotBlock);
        console.log("Attacker snapshot votes:", attackerSnapshotVotes);
        assertEq(attackerSnapshotVotes, 0, "attacker had no votes at snapshot");

        // 尝试投票 → 应该 revert
        vm.prank(attacker);
        vm.expectRevert("Governor: zero voting weight");
        governor.castVote(pid, 1);

        console.log("Flash loan attack blocked by snapshot mechanism!");
        console.log("Attacker voting power at snapshot:", attackerSnapshotVotes);
    }

    // ════════════════════════════════════════════════════════
    //  T8：Timelock 延迟保护
    // ════════════════════════════════════════════════════════
    function test_T8_TimelockDelay() public {
        console.log("\n=== T8: Timelock delay protection ===");

        // 快速走完投票流程
        address[] memory targets   = new address[](1);
        uint256[] memory values    = new uint256[](1);
        bytes[]   memory calldatas = new bytes[](1);
        targets[0]   = address(treasury);
        calldatas[0] = abi.encodeWithSignature("setFeeRate(uint256)", 50);

        vm.prank(alice);
        uint256 pid = governor.propose(targets, values, calldatas, "Timelock test");

        vm.roll(block.number + VOTING_DELAY + 1);
        vm.prank(alice);
        governor.castVote(pid, 1);
        vm.roll(block.number + VOTING_PERIOD + 1);

        governor.queue(pid);

        // 不等待延迟，立即尝试执行 → 应该失败
        // Timelock 会 revert "operation is not ready"
        // 注意：我们在 Governor 层面检查的是 Queued 状态
        // 真正的延迟检查在 Timelock.execute() 里
        vm.expectRevert();
        governor.execute(pid);

        // 等待 2 天后可以执行
        vm.warp(block.timestamp + TIMELOCK_DELAY + 1);
        governor.execute(pid); // 成功

        assertEq(treasury.feeRate(), 50);
        console.log("Timelock delay verified: executable only after 2 days");
    }

    // ════════════════════════════════════════════════════════
    //  T9：取消提案
    // ════════════════════════════════════════════════════════
    function test_T9_CancelProposal() public {
        address[] memory targets   = new address[](1);
        uint256[] memory values    = new uint256[](1);
        bytes[]   memory calldatas = new bytes[](1);
        targets[0]   = address(treasury);
        calldatas[0] = abi.encodeWithSignature("setFeeRate(uint256)", 50);

        vm.prank(alice);
        uint256 pid = governor.propose(targets, values, calldatas, "Cancel test");

        assertEq(uint(governor.state(pid)), uint(Governor.ProposalState.Pending));

        // 提案者取消
        vm.prank(alice);
        governor.cancel(pid);

        assertEq(uint(governor.state(pid)), uint(Governor.ProposalState.Cancelled));

        // 取消后无法投票
        vm.roll(block.number + VOTING_DELAY + 1);
        vm.prank(bob);
        vm.expectRevert("Governor: voting not active");
        governor.castVote(pid, 1);

        console.log("=== T9 passed: Proposal cancellation flow correct ===");
    }

    // ════════════════════════════════════════════════════════
    //  T10：Treasury 权限保护
    // ════════════════════════════════════════════════════════
    function test_T10_TreasuryAccessControl() public {
        // 直接调用 Treasury（非 Timelock）应该失败
        vm.prank(alice);
        vm.expectRevert("Treasury: caller is not timelock");
        treasury.setFeeRate(100);

        // 即使是 attacker 也不能绕过
        vm.prank(attacker);
        vm.expectRevert("Treasury: caller is not timelock");
        treasury.transfer(attacker, 1 ether);

        console.log("=== T10 passed: Treasury access control effective ===");
    }

    // ─── 辅助：打印提案详情 ──────────────────────────────────
    function _printProposalState(uint256 pid) internal view {
        Governor.ProposalState s = governor.state(pid);
        string[7] memory names = ["Pending","Active","Defeated","Succeeded","Queued","Executed","Cancelled"];
        console.log("Proposal state:", names[uint(s)]);
    }
}
