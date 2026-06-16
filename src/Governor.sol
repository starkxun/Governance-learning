// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// ============================================================
//  学习模块 3：Governor（核心治理合约）
// ============================================================
//
//  完整治理生命周期：
//  ─────────────────────────────────────────────────────────
//
//  [创建]         [投票期]         [队列]        [执行]
//  propose()  →  castVote()  →  queue()  →  execute()
//     |              |
//  快照区块      getPastVotes(snapshotBlock)
//
//  提案状态机：
//  ─────────────────────────────────────────────────────────
//  Pending  → 刚创建，投票还未开始（等待 votingDelay 区块）
//  Active   → 投票进行中
//  Defeated → 投票失败（反对票多 或 Quorum 未达到）
//  Succeeded → 投票通过，等待进入队列
//  Queued   → 已进入 Timelock 队列
//  Executed → 已执行完毕
//  Cancelled → 已取消
//
//  三个关键参数：
//  ─────────────────────────────────────────────────────────
//  votingDelay  : 提案创建后多少区块后开始投票（给社区反应时间）
//  votingPeriod : 投票持续多少区块
//  quorumNumerator: 投票通过所需的最低参与率（占总供应量的百分比）
//
//  投票权重快照（解决闪电贷攻击）：
//  ─────────────────────────────────────────────────────────
//  propose() 时记录 snapshotBlock = block.number + votingDelay - 1
//  castVote() 时调用 token.getPastVotes(voter, snapshotBlock)
//  → 无论投票时余额如何变化，权重由快照时的余额决定
//
// ============================================================

import {GovToken} from "./GovToken.sol";
import {Timelock} from "./Timelock.sol";

contract Governor {
    // ─── 不可变参数 ──────────────────────────────────────────
    GovToken public immutable token;
    Timelock public immutable timelock;

    // ─── 治理参数 ────────────────────────────────────────────
    uint256 public votingDelay;      // 区块数，提案创建到投票开始的间隔
    uint256 public votingPeriod;     // 区块数，投票持续时间
    uint256 public proposalThreshold; // 提案门槛（最低投票权）
    uint256 public quorumNumerator;  // Quorum 分子（分母固定 100）
    // quorumNumerator = 4 代表需要 4% 的总票权参与投票才有效

    // ─── 提案状态枚举 ────────────────────────────────────────
    enum ProposalState {
        Pending,    // 0
        Active,     // 1
        Defeated,   // 2
        Succeeded,  // 3
        Queued,     // 4
        Executed,   // 5
        Cancelled   // 6
    }

    // ─── 投票类型 ────────────────────────────────────────────
    // 学习点：很多治理系统有三种投票 For/Against/Abstain
    // Abstain 算入 Quorum 但不影响通过/失败
    enum VoteType { Against, For, Abstain }

    // ─── 提案结构 ────────────────────────────────────────────
    struct Proposal {
        uint256 id;
        address proposer;
        string description;
        // 执行目标（支持批量操作）
        address[] targets;
        uint256[] values;
        bytes[]   calldatas;
        // 时间/区块
        uint256 snapshotBlock;   // 快照区块：投票权以此区块为准
        uint256 voteStart;       // 投票开始区块
        uint256 voteEnd;         // 投票结束区块
        // 计票
        uint256 forVotes;
        uint256 againstVotes;
        uint256 abstainVotes;
        // 状态标志
        bool executed;
        bool cancelled;
        // Timelock
        bytes32 timelockId;      // 对应 Timelock 中的 operation ID
    }

    // ─── 存储 ────────────────────────────────────────────────
    uint256 public proposalCount;
    mapping(uint256 => Proposal) public proposals;
    // proposalId => voter => 是否已投票
    mapping(uint256 => mapping(address => bool)) public hasVoted;
    // proposalId => voter => 投票类型（用于查询）
    mapping(uint256 => mapping(address => VoteType)) public voterChoice;

    // ─── 事件 ────────────────────────────────────────────────
    event ProposalCreated(
        uint256 indexed proposalId,
        address indexed proposer,
        address[] targets,
        uint256[] values,
        bytes[]   calldatas,
        uint256   snapshotBlock,
        uint256   voteStart,
        uint256   voteEnd,
        string    description
    );

    event VoteCast(
        address indexed voter,
        uint256 indexed proposalId,
        uint8   support,     // 0=Against, 1=For, 2=Abstain
        uint256 weight,
        string  reason
    );

    event ProposalQueued(uint256 indexed proposalId, bytes32 timelockId, uint256 eta);
    event ProposalExecuted(uint256 indexed proposalId);
    event ProposalCancelled(uint256 indexed proposalId);

    // ─── 构造函数 ────────────────────────────────────────────
    constructor(
        GovToken _token,
        Timelock _timelock,
        uint256  _votingDelay,    // 例：1 区块（测试用），生产用 7200（约1天）
        uint256  _votingPeriod,   // 例：50400 区块（约1周）
        uint256  _proposalThreshold, // 例：1000e18
        uint256  _quorumNumerator    // 例：4（4%）
    ) {
        token    = _token;
        timelock = _timelock;
        votingDelay       = _votingDelay;
        votingPeriod      = _votingPeriod;
        proposalThreshold = _proposalThreshold;
        quorumNumerator   = _quorumNumerator;
    }

    // ════════════════════════════════════════════════════════
    //  核心函数 1：propose()
    // ════════════════════════════════════════════════════════
    //
    //  学习要点：
    //  1. 检查提案者的"历史"投票权（block.number - 1 的快照）
    //     防止有人借入代币来满足提案门槛后立即归还
    //  2. snapshotBlock 是投票权的基准点，在整个投票期内不变
    //
    function propose(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[]   calldata calldatas,
        string    calldata description
    ) external returns (uint256 proposalId) {
        require(targets.length > 0, "Governor: empty proposal");
        require(targets.length == values.length && targets.length == calldatas.length,
                "Governor: length mismatch");

        // 检查提案门槛（使用上一个区块的快照，防止闪电贷）
        uint256 proposerVotes = token.getPastVotes(msg.sender, block.number - 1);
        require(proposerVotes >= proposalThreshold, "Governor: below proposal threshold");

        proposalId = ++proposalCount;

        // 关键：快照区块 = 当前区块 + votingDelay - 1
        // 投票期开始时，快照已经确定，无法被操纵
        uint256 snapshotBlock = block.number + votingDelay - 1;
        uint256 voteStart     = block.number + votingDelay;
        uint256 voteEnd       = voteStart + votingPeriod;

        proposals[proposalId] = Proposal({
            id:           proposalId,
            proposer:     msg.sender,
            description:  description,
            targets:      targets,
            values:       values,
            calldatas:    calldatas,
            snapshotBlock: snapshotBlock,
            voteStart:    voteStart,
            voteEnd:      voteEnd,
            forVotes:     0,
            againstVotes: 0,
            abstainVotes: 0,
            executed:     false,
            cancelled:    false,
            timelockId:   bytes32(0)
        });

        emit ProposalCreated(
            proposalId, msg.sender, targets, values, calldatas,
            snapshotBlock, voteStart, voteEnd, description
        );
    }

    // ════════════════════════════════════════════════════════
    //  核心函数 2：castVote()
    // ════════════════════════════════════════════════════════
    //
    //  学习要点：
    //  1. 使用 snapshotBlock 查历史投票权，而非 balanceOf()
    //  2. 支持 Abstain：计入 Quorum 但不影响 For/Against 结果
    //  3. reason 参数：允许投票时附上理由（链上记录）
    //
    function castVote(uint256 proposalId, uint8 support) external returns (uint256 weight) {
        return _castVote(proposalId, msg.sender, support, "");
    }

    function castVoteWithReason(
        uint256 proposalId,
        uint8   support,
        string  calldata reason
    ) external returns (uint256 weight) {
        return _castVote(proposalId, msg.sender, support, reason);
    }

    function _castVote(
        uint256 proposalId,
        address voter,
        uint8   support,
        string  memory reason
    ) internal returns (uint256 weight) {
        require(state(proposalId) == ProposalState.Active, "Governor: voting not active");
        require(!hasVoted[proposalId][voter], "Governor: already voted");
        require(support <= 2, "Governor: invalid vote type");

        Proposal storage p = proposals[proposalId];

        // ★★★ 核心：用快照区块查历史余额 ★★★
        weight = token.getPastVotes(voter, p.snapshotBlock);
        require(weight > 0, "Governor: zero voting weight");

        hasVoted[proposalId][voter] = true;
        voterChoice[proposalId][voter] = VoteType(support);

        if (support == uint8(VoteType.For)) {
            p.forVotes += weight;
        } else if (support == uint8(VoteType.Against)) {
            p.againstVotes += weight;
        } else {
            // Abstain：算入 Quorum，但不决定胜负
            p.abstainVotes += weight;
        }

        emit VoteCast(voter, proposalId, support, weight, reason);
    }

    // ════════════════════════════════════════════════════════
    //  核心函数 3：queue()（进入 Timelock 队列）
    // ════════════════════════════════════════════════════════
    //
    //  学习要点：
    //  只有 Succeeded 状态的提案才能进入队列
    //  提案进队列后变为 Queued 状态，等待 Timelock delay
    //
    function queue(uint256 proposalId) external {
        require(state(proposalId) == ProposalState.Succeeded, "Governor: proposal not succeeded");

        Proposal storage p = proposals[proposalId];

        // salt = keccak256(description) 确保唯一性
        bytes32 salt = keccak256(bytes(p.description));

        // 批量操作：逐一加入 Timelock
        // 学习点：真实项目用 scheduleBatch，这里用循环简化
        bytes32 opId;
        for (uint256 i; i < p.targets.length; i++) {
            opId = timelock.hashOperation(
                p.targets[i],
                p.values[i],
                p.calldatas[i],
                bytes32(0), // predecessor：无依赖
                salt
            );
            timelock.schedule(
                p.targets[i],
                p.values[i],
                p.calldatas[i],
                bytes32(0),
                salt,
                timelock.minDelay()
            );
        }

        // 记录最后一个操作的 ID（简化，实际应存储所有）
        p.timelockId = opId;

        uint256 eta = block.timestamp + timelock.minDelay();
        emit ProposalQueued(proposalId, opId, eta);
    }

    // ════════════════════════════════════════════════════════
    //  核心函数 4：execute()（真正执行链上操作）
    // ════════════════════════════════════════════════════════
    //
    //  学习要点：
    //  Governor 调用 Timelock.execute()，Timelock 再调用实际目标合约
    //  这一层间接调用确保了延迟和权限控制
    //
    function execute(uint256 proposalId) external payable {
        require(state(proposalId) == ProposalState.Queued, "Governor: proposal not queued");

        Proposal storage p = proposals[proposalId];
        p.executed = true;

        bytes32 salt = keccak256(bytes(p.description));

        for (uint256 i; i < p.targets.length; i++) {
            timelock.execute{value: p.values[i]}(
                p.targets[i],
                p.values[i],
                p.calldatas[i],
                bytes32(0),
                salt
            );
        }

        emit ProposalExecuted(proposalId);
    }

    // ════════════════════════════════════════════════════════
    //  核心函数 5：cancel()
    // ════════════════════════════════════════════════════════
    function cancel(uint256 proposalId) external {
        Proposal storage p = proposals[proposalId];
        // 只有提案者可以取消，且只能在未开始投票前
        require(msg.sender == p.proposer, "Governor: not proposer");
        ProposalState s = state(proposalId);
        require(s == ProposalState.Pending || s == ProposalState.Active,
                "Governor: cannot cancel");
        p.cancelled = true;
        emit ProposalCancelled(proposalId);
    }

    // ════════════════════════════════════════════════════════
    //  状态查询：state()
    // ════════════════════════════════════════════════════════
    //
    //  学习要点：这是最重要的查询函数，理解每个状态的转换条件
    //
    function state(uint256 proposalId) public view returns (ProposalState) {
        Proposal storage p = proposals[proposalId];

        require(p.id != 0, "Governor: unknown proposal");

        if (p.cancelled) return ProposalState.Cancelled;
        if (p.executed)  return ProposalState.Executed;

        // Timelock 已执行（通过 Timelock 状态反查）
        if (p.timelockId != bytes32(0) && timelock.isOperationDone(p.timelockId)) {
            return ProposalState.Executed;
        }

        // 投票还未开始
        if (block.number < p.voteStart) return ProposalState.Pending;

        // 投票进行中
        if (block.number <= p.voteEnd) return ProposalState.Active;

        // 投票已结束，判断结果
        if (_quorumReached(proposalId) && _voteSucceeded(proposalId)) {
            // 是否已进入 Timelock 队列
            if (p.timelockId != bytes32(0) && timelock.isOperationPending(p.timelockId)) {
                return ProposalState.Queued;
            }
            return ProposalState.Succeeded;
        }

        return ProposalState.Defeated;
    }

    // ─── 内部判断函数 ────────────────────────────────────────

    // Quorum：参与投票（For + Against + Abstain）>= 总供应量的 quorumNumerator%
    // 学习点：Abstain 计入 Quorum，鼓励参与，但不影响投票结果
    function _quorumReached(uint256 proposalId) internal view returns (bool) {
        Proposal storage p = proposals[proposalId];
        uint256 totalVotes  = p.forVotes + p.againstVotes + p.abstainVotes;
        uint256 totalSupply = token.getPastTotalSupply(p.snapshotBlock);
        return totalVotes * 100 >= totalSupply * quorumNumerator;
    }

    // 简单多数：For > Against
    function _voteSucceeded(uint256 proposalId) internal view returns (bool) {
        Proposal storage p = proposals[proposalId];
        return p.forVotes > p.againstVotes;
    }

    // ─── 公开查询 ────────────────────────────────────────────
    function quorum(uint256 blockNumber) public view returns (uint256) {
        return token.getPastTotalSupply(blockNumber) * quorumNumerator / 100;
    }

    function getProposal(uint256 proposalId) external view returns (Proposal memory) {
        return proposals[proposalId];
    }
}
