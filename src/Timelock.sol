// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// ============================================================
//  学习模块 2：时间锁 (Timelock)
// ============================================================
//
//  核心问题：为什么需要 Timelock？
//  ─────────────────────────────────────────────────────────
//  没有 Timelock 的治理流程：
//    提案通过 → 立即执行
//
//  风险：即使社区发现执行的操作有问题，也来不及反应。
//  攻击者如果控制了足够投票权，可以在一个区块内发起+通过+执行
//  恶意提案，比如把协议资金全部转走。
//
//  有 Timelock 的治理流程：
//    提案通过 → 进入队列（queued）→ 等待延迟期 → 执行
//
//  延迟期内（通常 2-7 天），社区可以：
//    - 审查即将执行的操作
//    - 如发现问题，紧急取消提案
//    - 必要时撤出资金（如果协议被攻击）
//
//  关键角色（Role-based Access Control）：
//  ─────────────────────────────────────────────────────────
//  PROPOSER_ROLE  : 谁可以把提案加入队列（通常是 Governor 合约）
//  EXECUTOR_ROLE  : 谁可以执行已到期的操作（通常是 Governor 合约）
//  CANCELLER_ROLE : 谁可以紧急取消（通常是多签钱包或 Guardian）
//  ADMIN_ROLE     : 管理角色，部署后应该放弃（renounce），实现去中心化
//
//  Operation 状态机：
//  ─────────────────────────────────────────────────────────
//  Unset → Pending → Ready → Done
//                 ↘ Cancelled
//
//  opId = keccak256(target, value, data, predecessor, salt)
//  同样的操作用同一个 salt 只能执行一次（防重放）
//
// ============================================================

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";

contract Timelock is AccessControl {
    // ─── 角色 ────────────────────────────────────────────────
    bytes32 public constant PROPOSER_ROLE  = keccak256("PROPOSER_ROLE");
    bytes32 public constant EXECUTOR_ROLE  = keccak256("EXECUTOR_ROLE");
    bytes32 public constant CANCELLER_ROLE = keccak256("CANCELLER_ROLE");

    // ─── 核心状态 ────────────────────────────────────────────
    uint256 public minDelay; // 最小延迟（秒）

    // opId => 可执行时间戳（0 = 不存在，1 = 已完成）
    mapping(bytes32 => uint256) public timestamps;

    uint256 private constant _DONE_TIMESTAMP = 1;

    // ─── 事件 ────────────────────────────────────────────────
    event CallScheduled(
        bytes32 indexed id,
        address indexed target,
        uint256 value,
        bytes data,
        bytes32 predecessor,
        uint256 delay
    );
    event CallExecuted(bytes32 indexed id, address indexed target, uint256 value, bytes data);
    event CallCancelled(bytes32 indexed id);
    event MinDelayChange(uint256 oldDelay, uint256 newDelay);

    // ─── 构造函数 ────────────────────────────────────────────
    constructor(
        uint256 _minDelay,
        address[] memory proposers,    // 通常是 Governor 地址
        address[] memory executors,    // 通常是 Governor 地址
        address[] memory cancellers    // 通常是多签/Guardian
    ) {
        minDelay = _minDelay;
        emit MinDelayChange(0, _minDelay);

        // 部署者获得 DEFAULT_ADMIN_ROLE（用于初始配置）
        // 学习点：生产环境应在配置完成后 renounce 此角色
        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);

        for (uint256 i; i < proposers.length; i++) {
            _grantRole(PROPOSER_ROLE, proposers[i]);
        }
        for (uint256 i; i < executors.length; i++) {
            _grantRole(EXECUTOR_ROLE, executors[i]);
        }
        for (uint256 i; i < cancellers.length; i++) {
            _grantRole(CANCELLER_ROLE, cancellers[i]);
        }
    }

    // ─── 接收 ETH（执行时可能需要转发 value）────────────────
    receive() external payable {}

    // ─── 计算 Operation ID ──────────────────────────────────
    // 学习点：salt 的作用——同一操作可以用不同 salt 多次排队
    // 但通常只用一次性的 salt（如 keccak256(description)）
    function hashOperation(
        address target,
        uint256 value,
        bytes calldata data,
        bytes32 predecessor,
        bytes32 salt
    ) public pure returns (bytes32) {
        return keccak256(abi.encode(target, value, data, predecessor, salt));
    }

    // ─── 查询 Operation 状态 ────────────────────────────────
    function isOperation(bytes32 id) public view returns (bool) {
        return timestamps[id] > 0;
    }

    function isOperationPending(bytes32 id) public view returns (bool) {
        return timestamps[id] > _DONE_TIMESTAMP;
    }

    function isOperationReady(bytes32 id) public view returns (bool) {
        uint256 ts = timestamps[id];
        return ts > _DONE_TIMESTAMP && ts <= block.timestamp;
    }

    function isOperationDone(bytes32 id) public view returns (bool) {
        return timestamps[id] == _DONE_TIMESTAMP;
    }

    // ─── 核心函数 1：schedule（加入队列）────────────────────
    // 学习点：predecessor 允许依赖链——必须先执行 A 才能执行 B
    // 普通提案 predecessor = bytes32(0)（无依赖）
    function schedule(
        address target,
        uint256 value,
        bytes calldata data,
        bytes32 predecessor,
        bytes32 salt,
        uint256 delay
    ) external onlyRole(PROPOSER_ROLE) {
        bytes32 id = hashOperation(target, value, data, predecessor, salt);

        require(!isOperation(id), "Timelock: operation already scheduled");
        require(delay >= minDelay, "Timelock: insufficient delay");

        // predecessor 约束：前置操作必须已完成（或无前置）
        if (predecessor != bytes32(0)) {
            require(isOperationDone(predecessor), "Timelock: missing dependency");
        }

        timestamps[id] = block.timestamp + delay;

        emit CallScheduled(id, target, value, data, predecessor, delay);
    }

    // ─── 核心函数 2：execute（执行）────────────────────────
    function execute(
        address target,
        uint256 value,
        bytes calldata data,
        bytes32 predecessor,
        bytes32 salt
    ) external payable onlyRole(EXECUTOR_ROLE) {
        bytes32 id = hashOperation(target, value, data, predecessor, salt);

        require(isOperationReady(id), "Timelock: operation is not ready");

        // 先标记完成（防重入）
        timestamps[id] = _DONE_TIMESTAMP;

        // 执行低级调用
        (bool success, bytes memory returndata) = target.call{value: value}(data);
        if (!success) {
            // 透传 revert 原因
            if (returndata.length > 0) {
                assembly {
                    revert(add(32, returndata), mload(returndata))
                }
            } else {
                revert("Timelock: underlying transaction reverted");
            }
        }

        emit CallExecuted(id, target, value, data);
    }

    // ─── 核心函数 3：cancel（紧急取消）──────────────────────
    function cancel(bytes32 id) external onlyRole(CANCELLER_ROLE) {
        require(isOperationPending(id), "Timelock: operation cannot be cancelled");
        timestamps[id] = 0;
        emit CallCancelled(id);
    }

    // ─── 修改延迟（只有 Timelock 自身可以调用，需经过治理）──
    function updateDelay(uint256 newDelay) external {
        require(msg.sender == address(this), "Timelock: caller must be timelock");
        emit MinDelayChange(minDelay, newDelay);
        minDelay = newDelay;
    }
}
