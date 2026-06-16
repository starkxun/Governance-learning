# 链上治理协议学习项目

> 学习路径：借贷 & 质押 → **链上治理** → OpenZeppelin Governor / Compound Bravo

---

## 项目结构

```
governance-learning/
├── src/
│   ├── GovToken.sol    # 模块 1：治理代币（ERC20Votes）
│   ├── Timelock.sol    # 模块 2：时间锁
│   ├── Governor.sol    # 模块 3：核心治理逻辑
│   └── Treasury.sol    # 模块 4：DAO 金库（被治理的目标合约）
├── test/
│   └── Governance.t.sol  # 10 个测试场景
└── script/
    └── Deploy.s.sol    # 部署脚本
```

---

## 四个核心概念（按学习顺序）

### 1. GovToken — 为什么普通 ERC20 不够？

| 普通 ERC20 | ERC20Votes |
|-----------|-----------|
| `balanceOf()` = 当前余额 | `getPastVotes(addr, blockN)` = 历史快照 |
| 可被闪电贷操控 | 快照已确定，无法改变 |
| 无委托机制 | `delegate()` 显式激活投票权 |

**关键理解**：`delegate()` 是参与治理的入口。不委托 = 不能投票。

```solidity
// 自己的票自己用
token.delegate(msg.sender);

// 委托给别人（流动性委托）
token.delegate(trustedDelegate);
```

---

### 2. Timelock — 为什么提案通过不能立即执行？

```
没有 Timelock：攻击者控制51% → 提案通过 → 立即转走所有资金
有  Timelock：攻击者控制51% → 提案通过 → 等待2天 → 社区发现 → 紧急取消
```

**角色分工**：
- `PROPOSER_ROLE` → Governor 合约（只有治理可以排队）
- `EXECUTOR_ROLE` → Governor 合约（只有治理可以执行）
- `CANCELLER_ROLE` → 多签钱包（紧急时可以取消）

**Operation 状态机**：
```
Unset → Pending（schedule后）→ Ready（delay到期）→ Done（execute后）
                            ↘ Cancelled（cancel后）
```

---

### 3. Governor — 提案生命周期

```
block.number:  100        101        102~151      152
                │          │             │          │
propose()   ──►│          │             │          │
                │◄─delay─►│◄──period──►│          │
                │       voteStart    voteEnd      │
                │          │             │          │
                │       castVote()      │       queue()
                │                                   │
                │         +2days                    │
                │                              execute()
```

**提案状态**：
```
Pending → Active → Defeated（反对多 或 Quorum不足）
                → Succeeded → Queued → Executed
                → Cancelled
```

**Quorum（法定人数）**：
- 防止小数量代币通过重大提案
- 本项目设置：参与投票需 ≥ 4% 总供应量
- 弃权票（Abstain）计入 Quorum 但不影响通过/失败

---

### 4. Treasury — 治理控制什么？

```solidity
// 只有 Timelock 可以调用（= 只有通过治理才能调用）
modifier onlyTimelock() {
    require(msg.sender == timelock, "not timelock");
    _;
}

// 治理提案的真正"目标"
function setFeeRate(uint256 newRate) external onlyTimelock { ... }
```

**提案 calldata 的编码方式**：
```solidity
// 提案要调用 treasury.setFeeRate(50)
bytes memory calldata = abi.encodeWithSignature("setFeeRate(uint256)", 50);

// 提案要调用 treasury.transfer(recipient, 1 ether)
bytes memory calldata = abi.encodeWithSignature("transfer(address,uint256)", recipient, 1 ether);
```

---

## 安全漏洞对比

| 漏洞 | 有漏洞的代码 | 修复后 |
|------|------------|--------|
| 闪电贷攻击 | `balanceOf(msg.sender)` | `getPastVotes(voter, snapshotBlock)` |
| 即时执行 | 直接调用目标合约 | 通过 Timelock 延迟执行 |
| 无参与要求 | 只看 For > Against | Quorum + For > Against |
| 无实际效果 | `executed = true` | `target.call(calldata)` |

---

## 运行测试

```bash
# 安装依赖（在项目根目录）
forge install OpenZeppelin/openzeppelin-contracts

# 运行所有测试
forge test -vvv

# 运行单个测试
forge test --match-test test_T3_FullGovernanceFlow -vvv

# 查看 gas 消耗
forge test --gas-report
```

---

## 学完这里，下一步读什么？

### 推荐阅读顺序

1. **OpenZeppelin Governor**（`contracts/governance/`）
   - 对比：我们的 `Governor.sol` vs `Governor.sol` + `GovernorVotes.sol` + `GovernorTimelockControl.sol`
   - 重点看：模块化设计、`_countVote` 钩子、`GovernorSettings`

2. **Compound Governor Bravo**
   - 历史上最重要的治理合约实现
   - 重点看：`castVoteBySig`（链下签名投票）

3. **Uniswap DAO**
   - 基于 Compound Bravo fork
   - 重点看：流动性委托（delegation 的实际使用）

4. **Aave Governance V3**（进阶）
   - 跨链治理：L1 投票 → L2 执行
   - PowerStrategy（多种代币合并投票权）

### 审计时关注点

学完本项目后，审计治理合约应检查：
- [ ] `castVote` 是否用 `getPastVotes` 而非 `balanceOf`
- [ ] 是否有 Quorum 检查
- [ ] Timelock 的 `PROPOSER_ROLE` 是否只给了 Governor
- [ ] `execute` 是否真的执行了链上操作
- [ ] `cancel` 权限是否合理（不能让任何人随意取消）
- [ ] 提案 ID 是否从 0 开始（ID=0 的默认值问题）
