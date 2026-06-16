// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// ============================================================
//  学习模块 1：治理代币 (Governance Token)
// ============================================================
//
//  核心概念：ERC20Votes
//  ─────────────────────────────────────────────────────────
//  普通 ERC20 balanceOf() 返回"当前"余额，无法防止闪电贷攻击。
//  ERC20Votes 在每次余额变化时写入一条 Checkpoint（检查点）：
//
//    Checkpoint { fromBlock: uint32, votes: uint224 }
//
//  getPastVotes(account, blockNumber) 用二分查找返回
//  指定区块时的余额快照——这是安全治理的基础。
//
//  另一个关键机制：委托 (Delegation)
//  ─────────────────────────────────────────────────────────
//  ERC20Votes 中，投票权不会自动生效，持有人必须先 delegate()
//  才能让自己（或他人）获得对应的投票权重。
//
//  原因：写 Checkpoint 消耗 gas，如果每次 transfer 都自动
//  更新所有人的 checkpoint，成本太高。delegate() 是显式选择
//  参与治理的入口。
//
//  常见模式：
//    token.delegate(msg.sender)  → 自我委托，自己的票自己用
//    token.delegate(alice)       → 把票权委托给 alice
//
// ============================================================

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Votes} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Votes.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Nonces} from "@openzeppelin/contracts/utils/Nonces.sol";

contract GovToken is ERC20, EIP712, ERC20Votes, Ownable {
    // 最大供应量：1,000,000 枚
    uint256 public constant MAX_SUPPLY = 1_000_000e18;

    // ─── 事件 ───────────────────────────────────────────────
    // ERC20Votes 已内置 DelegateChanged 和 DelegateVotesChanged 事件
    // 这里额外记录 mint 行为方便追踪
    event TokensMinted(address indexed to, uint256 amount);

    constructor(address initialOwner)
        ERC20("Governance Token", "GOV")
        EIP712("Governance Token", "1")
        Ownable(initialOwner)
    {}

    // ─── Mint（仅 Owner）────────────────────────────────────
    // 学习点：真实项目通常有更复杂的分发机制（Vesting / Airdrop）
    // 这里简化为 owner 直接 mint
    function mint(address to, uint256 amount) external onlyOwner {
        require(totalSupply() + amount <= MAX_SUPPLY, "GovToken: exceeds max supply");
        _mint(to, amount);
        emit TokensMinted(to, amount);
    }

    // ─── ERC20Votes 必须重写的函数 ───────────────────────────
    // Solidity 多继承冲突：ERC20 和 ERC20Votes 都定义了 _update
    // 必须显式指定调用顺序
    function _update(address from, address to, uint256 amount)
        internal
        override(ERC20, ERC20Votes)
    {
        super._update(from, to, amount);
        // super._update 会触发 ERC20Votes 的 checkpoint 写入
    }

    // ─── 便捷查询 ────────────────────────────────────────────
    // 查询某地址在指定区块的历史投票权（快照）
    // 直接继承自 ERC20Votes：getPastVotes(account, timepoint)
    // 直接继承自 ERC20Votes：getVotes(account) 查当前投票权
    // 直接继承自 ERC20Votes：delegates(account) 查委托对象
}
