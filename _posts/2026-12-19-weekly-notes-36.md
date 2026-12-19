---
layout: post
title: "boltdb-rs：AI 开发中的 Spec、形式化验证与测试实践"
description: "boltdb-rs：AI 开发中的 Spec、形式化验证与测试实践"
author: "魏仁言"
date:  2026-12-19 15:46:36 +0800
categories: life notes
toc: true
---

> 代码可以让 AI 写，但“对不对”这件事，不能也交给 AI 自己说。

这个仓库最早是 2020 年 5 月开的，那时候只有 README、LICENSE 和几个空模块。中间断断续续写写停停，直到 2026 年年底，才真正把它当成一个系统工程来做：目标不是“用 Rust 再写一个 key-value 库”，而是做一个和 etcd-io/bbolt v1.4.0 文件格式兼容、API 对齐、能双向读写的移植版本。

项目地址：[文档](https://savechina.github.io/boltdb-rs/) · [GitHub 仓库](https://github.com/savechina/boltdb-rs)。

最后结果还不错：241 个导出符号、282 个参考入口点、553 个公开测试、10 个 fuzz target、92 条 Verus 证明、29 个 Kani harness、299 条 Go/Rust 等价数据集，全部通过。

但写这篇文章，不是想晒数字。我更想讲讲：这个项目从手工一点点写，到后来把 AI 放进开发流程里，中间到底踩了哪些坑；Spec 该怎么写；多模型交叉评审怎么才不流于形式；以及为什么我认为，AI 开发最值钱的经验，是**一直在构建验证系统本身**。

这篇不想写成方法论教程，就当是一段开发流水账的复盘：这个项目怎么来的，用了 AI 之后遇到什么麻烦，中间做对了什么、又踩了什么坑，最后留下了什么。

---

## 这个项目是怎么走到今天的

最早的提交在 2020 年 5 月，基本就是个空壳。真正开始写 Page、Inode、Node、Tx、Bucket、Cursor 这些，是 2024 年 3 月到 2025 年 3 月。

那段时间完全是手工写。说是手工，其实也是摸着石头过河：页结构先搭起来，节点和事务接口一点点补，中间还试过各种 Rust 共享所有权的写法，`Arc`、`Weak`、`Cell` 都上过。能看出来当时想的是“先把 bbolt 的形搬过来”。

但问题也很明显。到 2026 年 2 月，我让 AI 对代码库做了一次模块级盘点，结论挺扎心：

> 类型和接口已经很多了，但不少真正干活的函数还是 `todo!()`，cursor、node、事务提交和文件 I/O 都还没真正跑通。

到 2026 年 12 月 1 日做 developer experience 审计的时候，问题被量化得更难看：

- `src/` 里有 48 个 `todo!()`；
- 当时 26 个测试能过；
- README 里的示例复制下来有 4 个编译错误；
- `docs/getting-started.md` 是空的；
- `DB::open` 对不存在的路径、普通文本文件甚至空路径，都可能给你返回 `Ok`。

现在回头看，手工阶段不是白做。它至少把磁盘布局、页面结构、B+tree 的骨架和 Rust 侧的类型表达搭出来了。但它解决不了另一个问题：这东西到底能不能用，文件能不能和 Go 互通，出错的时候会不会丢数据。

也就是说，手工阶段解决的是“我知道它大概应该长什么样”，还没解决“它真的对”。

2026 年 11 月 30 日，项目开始做系统化的 Spec 驱动重写。从那天到 12 月 19 日，整个开发方式基本换了一遍：

- 11 月 30 日：建立 `001-bolt-foundation` 的 spec、plan、contracts、parity matrix；
- 12 月 1 日：做架构、测试、性能和 DX 评审；
- 12 月 6 日：把 Verus、Kani、TLA+ + TLC、fuzz、property test、Go interop 这套验证体系定下来；
- 12 月 9 日到 12 日：核心引擎、双向 Go interop 和大量验证门禁落地；
- 12 月 14 日到 16 日：工程评审发现 23 个问题，补上小页 regime、独立 page graph、TLA+/TLC 缺陷矩阵和 mutation budget；
- 12 月 17 日到 19 日：完成完整参考表面，补 CLI 示例、surgery feature、failpoint、power-loss 测试，重写用户文档，整理全局 ADR。

所以这不是“某天突然让 AI 把项目全部重写”。更像是：原来手工攒了一堆零件，后来终于决定按工程图纸重新装一遍，而且每一颗螺丝都要有检验记录。

---

## 用了 AI 之后，真正难的是什么

AI 写代码确实快。快到什么程度？以前一个下午写不完的样板，现在可能十分钟就有一版。

但写存储引擎，最怕的不是“写不出来”，而是“写出来看着挺像那么回事，其实是错的”。

普通业务代码错了，可能只是一个接口返回不对。存储引擎错了，可能是：

- 一个页被重复释放；
- commit 的时候元数据先落盘，数据还没 sync；
- 读事务拿着 mapping snapshot，writer 一 remap 把它脚下内存换了；
- 已经删掉的 bucket 还在引用旧页面；
- 一个测试全绿，但它根本没走到第二层 B+tree。

所以我把任务重新定义了一下：**不是让 AI 写更多代码，而是让 AI 写的代码能被验证、能复核、能长期维护。**

这里面有几个层次，少一层都不行：

1. 能不能编译、过 lint、没有明显 panic 和 unsafe 越界；
2. API 行为、错误类型、状态转换对不对；
3. 边界输入、小页、多层树、空 bucket、越界 key 会不会出问题；
4. 写失败、sync 失败、崩溃、meta torn write 之后能不能恢复；
5. 单 writer / 多 reader、snapshot、pin、remap、文件锁有没有竞态；
6. 文件字节、错误语义、API 符号跟 Go bbolt v1.4.0 是否兼容，不兼容的地方有没有明确记录；
7. 测试、证明、证据和代码 revision 能不能互相对上；
8. 文档里的示例、术语、边界跟实际行为是不是一致。

后来我慢慢发现，这里有一条很朴素的规律，我把它叫做“非对称性验证”：

> 生成是便宜的、发散的、乐观的；验证是昂贵的、收敛的、对抗的。

这不是什么数学定理，就是一个很现实的工程感受。

写代码可以并发生成十个版本，验证却要一个个跑、一个个比对。测试通过只说明“这组输入没撞到问题”，一个反例却能把你所有“应该没问题”都打回去。模型说“我已经实现了”是弱证据，能按固定命令复现输出、能证明满足某个不变量，才是强证据。

所以真正要做的，不是多生成几个候选，而是把验证这件事系统化。

---

## 我后来是怎么做的

先说清楚分工：从 2026 年 11 月底开始，整个 AI Native 阶段基本都是**我指挥 AI 来写实现**，不是我自己一行行敲 Rust。

我负责的是目标、兼容边界、契约、优先级、写集划分、评审和最后拍板；AI agent 负责读代码、出方案、写代码、补测试、跑门禁、修回归、写文档和整理证据。共享模块我一般只让一个 lane 写，其他 agent 只做评审或只读检查，避免几个 AI 同时改同一块，最后互相覆盖。

所以下面这些“怎么做的”，准确说是我怎么下任务、怎么约束、怎么验收，以及 AI 写完之后我怎么确认它真的对。

### 1. 把 Spec 写成一份能执行的合同

我以前写文档，容易写成“背景 + 功能列表”。这次我逼着自己把它写成一组互相引用的合同：

```text
docs/specs/001-bolt-foundation/
├── spec.md
├── plan.md
├── tasks.md
├── research.md
├── data-model.md
├── api-contract.md
├── parity-matrix.md
├── hidden-state-inventory.md
├── quickstart.md
├── contracts/
└── checklists/
```

最关键的变化是：我给自己定了个规矩，每改动一个东西，先问四个问题——**影响了什么状态？经过什么转换？碰了哪个 API 或文件格式边界？用哪个自动化验证来证明？**

比如“删一个 bucket”，不能只写“实现 delete_bucket”。你得说清楚：

- 删的是事务内 live tree，还是已经落盘的 page；
- 页面进 pending 还是直接释放；
- reader pin 会不会挡住复用；
- 错误优先级怎么跟 Go 对齐；
- 用哪个 API 测试、哪个 page graph 检查、哪个 Go 对比来证明。

这些问题写清楚之后，AI 发挥的空间小了，但写歪的概率也小了很多。

后来我还养成了两个习惯。

一个是**决策要留痕，而且允许被推翻**。Spec 里有一堆 Clarification Session，每次改主意都写清楚：当时怎么问的、选了什么、哪条旧结论被 supersede。比如 logger 的设计，从“只做 Go 风格 Logger trait”，到“桥接 Rust log crate”，再到“保留 bbolt 兼容 Logger，同时未设置时走 log facade，这样 env_logger、tracing 自然接入”，来回改了好几轮。要是只靠聊天记忆，AI 早就在新会话里把旧方案又发明一遍了。

另一个是**把“不做什么”写死**。AI 很容易过度实现：说兼容 bbolt，它顺手把 main 分支没发布的 API 也做了；说支持 CLI，它想把 CLI 做成默认产品。所以 Spec 里明确写了：只兼容 v1.4.0；CLI 只是 `examples/bbolt.rs`；surgery 是 opt-in feature；raw page 访问只在明确边界内；有些危险操作宁可拒绝，也不复制 Go 的数据丢失行为。

还有一点：**规则只能有一个出处**。格式常量集中在 `src/common/types.rs`，文件格式看 `contracts/file-format.md`，API 看 `api-contract.md`，隐藏状态和它的验证归属看 `hidden-state-inventory.md`，架构决策最后放到 `docs/arch.md` 的 ADR。AI 很会复制，也很会顺手改一点，如果同一个规则散在五个地方，迟早漂移。

### 2. 多个 LLM Provider，怎么交叉评审才不是凑热闹

多模型交叉评审这件事，听起来特别顺：A 设计、B 评审、C 实现，最后投票。

实际做下来，我觉得重点根本不是“凑几家的模型”，而是**让不同视角去挑战同一个实现**。

我当时试了几种交叉方式：

- 把写代码的 agent 和做架构 / 测试 / 性能 / DX review 的 agent 分开，不让它们共享同一段执行上下文；
- 同一份 plan 分别让 scope、architecture、test、performance、DX 视角去挑毛病；
- 尝试用 Codex 做 outside voice，作为独立第二意见；
- 关键决策最后都拿回来自己确认，不让模型投票。

`verify/evidence/conversion-ledger.json` 里能看到早期 LLM 辅助行的 provenance，比如：

```text
model_tool_version: "Codex agent, 2026-12-06"
task_digest: "sha256:..."
reviewer: "Repository owner (session user)"
review_date: "2026-12-06"
```

但这里有个很真实的细节：Codex Code 的 outside voice 在这台机器上试了好几次，都没跑起来。原因是 custom provider 没有配置 frontier plan-review model，报 `custom_provider_requires_model`。我在 review 记录里写的是 **outside voice unavailable — missing coverage**，不是“已经多模型交叉评审通过”。

我觉得这是多 provider 评审的第一条规矩：**跑没跑，老实写。**

没跑就写清楚为什么没跑、缺了哪类独立视角、后面怎么补。不能把模型不可用混进“多模型验证”里，那就没意思了。

那多模型到底怎么合作才有用？我的体会是：

- 给所有 reviewer 同一份权威输入：同一个 commit、同一份 spec/contract、同一组命令输出；
- 问题要具体：文件、行号、复现命令、违反哪条 invariant，区分“已验证”和“只是推断”；
- review 结果要能落到任务：加 regression test、补 contract、标 superseded、开 task，或者只是记录但不阻塞；
- 区分阻塞问题和信息性建议，不要把所有意见混成一锅粥。

说到底，多 provider 不是让模型投票选答案，而是用不同的眼睛找同一个问题：**实现者容易合理化自己刚写的代码，换一个上下文、换一个角色、换一个模型，才更容易看出哪里不对。**

### 3. 几次会话，改变了我的判断

中间有很多会话，但真正让我改主意的，大概就下面这么几个。

#### 2026 年 2 月：类型很多，活还没干

那次我让 AI 盘点项目结构。它列了一堆模块和类型，看起来挺完整：DB、Tx、Bucket、Cursor、Node、Freelist、Page、Meta……

然后结论是：很多核心操作还是 `todo!()`，测试很少，事务提交和文件 I/O 没真正跑通。

那次给了我一个很直接的提醒：**文件多、类型多，不等于系统完成。** 你要先定义什么叫“能用”，不然 AI 只能照着现有代码继续往外扩。

#### 2026 年 12 月 1 日：让 AI 当一次第一次上手的用户

这次我没让 AI 读代码，而是让它按一个真实用户的路径走一遍：

1. `cargo add boltdb-rs`；
2. 复制 README 示例；
3. 编译、运行；
4. 打开 docs 和 rustdoc；
5. 把每一步卡住的地方记下来。

结果就是前面说的：README 示例 4 个编译错误、`DB::open` 对错误路径返回 `Ok`、getting-started 空文件、48 个 `todo!()`、26 个测试。

这次会话之后，我把注意力从“内部看起来完整”转到了“用户到底能不能走通”。后来 README、quickstart、`docs/src` 和 examples 的大量改写，都是从这类用户路径审计来的。

#### 2026 年 12 月 6 日：形式化工具到底各管什么

那次讨论的核心问题是：Verus、Kani、TLA+、fuzz、property test 到底分别在证明什么？

最后我定下来的分工是：

- Verus：对所有输入证明纯 Rust 函数和状态转换的性质；
- Kani：对生产代码做有界 MIR 检查，覆盖 panic、溢出、越界、边界分支；
- TLA+：用数学逻辑给 commit、B+tree、freelist、reader pin 这些隐藏状态和协议动作写规范；具体由 TLC（显式状态模型检查器）检查安全性不变量；
- property / fuzz：动态采样、缩小反例；
- Shuttle：确定性并发调度；
- Go bbolt：行为和文件格式的 oracle。

这次会话最大的价值，是让我放弃“有一种工具能包打天下”的幻想。后来还专门补了 `formal_pin`，保证 Verus 证明的镜像跟生产代码是同一个东西；又给 TLA+ 加了缺陷注入，保证模型不是空转。

#### 2026 年 12 月 14 日：最疼的一课，门禁全绿，但测试根本没看见 bug

这次工程评审把我之前没看见的 ERF-001 到 ERF-009 一批问题翻了出来。但最让我后背发凉的不是 bug 本身，是为什么门禁没发现：

- 随机测试、属性测试、模型测试都没真正走到小页多叶节点的场景；
- checklist 里有条目在没有对应证据的情况下被勾了；
- TLA+ 模型没有表达这些出错的状态转换；
- 有些测试只做了常量检查，没断言真正的行为。

一句话：**不是没测试，是测试没走到会失败的地方。**

那次之后我才逼着自己补上小页 regime（强制断言 `depth >= 2`、`leaf_page_n >= 3`）、独立 page graph 检查器、10,000 次 model comparison、Shuttle 调度、Miri 范围扩大、mutation budget 和 hidden-state inventory。

也是从那时候起，我不太信“测试全绿”这句话了。我会先问：这个测试如果实现坏了，它真的会红吗？

#### 2026 年 12 月 17 日到 19 日：代码、Spec、文档，其实是同一个系统的不同视图

最后几天，我指挥几条 AI lane 并行收尾：让它们分别补 241 个导出符号和 282 个入口点、加 CLI example、surgery feature、failpoint、power-loss 测试，反复做 cross-artifact consistency audit，把 001 的主要设计记录提升到全局 `docs/arch.md` ADR，再按普通用户视角重写 `docs/src`。

那几天我最大的体会是：

> 代码、测试、Spec、Plan、文档、Ledger 不是六份文档，是同一个系统的六个视图。

只要它们不一致，AI 就会在不同上下文里挑不同的“事实”。所以最后的工作不只是补功能，而是让每个视图都能被检查、互相引用。

### 4. 验证系统是怎么一点点长出来的

做到最后，我最想分享的不是某个单点工具，而是**验证系统真是一点点长出来的**。

我一开始也只有普通测试。后来发现“测试全绿”可能什么都没覆盖，才逼着自己一样样补。补到最后，变成了一套分层的验证方式。

| 方法 | 我是怎么用的 | 它主要抓什么 |
|---|---|---|
| 跨实现差分测试 | Rust 和 Go bbolt v1.4.0 跑同一份操作日志，逐步比较返回值、错误类别和提交后快照；双向读文件；用 Go 的 `Tx.Check` 检查 Rust 文件 | 内部自洽但跟 bbolt 不兼容的问题 |
| Replay Protocol v2 | JSON 操作日志覆盖事务、bucket、cursor、sequence、move、导出等动作；首次不一致时用 delta debugging 缩小操作序列 | 复杂操作序列里的边界差异 |
| Replay Corpus | 把最小失败序列永久保存进 `tests/corpus/differential/`，每次修改后重放 | 防止同一个坑掉两次 |
| Model-based Testing | 用 `BTreeMap` 当可执行模型，随机 put/delete/cursor/reopen，一边跑模型一边跑 Rust 实现并逐步对照；10,000 次操作 + reopen | 算法行为偏差、持久化错误 |
| 小页 regime | 固定 1 KiB 页面、特定 value 大小和 key 数量，强制生成 merge / deep / prepend 场景，并断言 `depth >= 2`、`leaf_page_n >= 3` | 测试根本没到达问题状态 |
| 独立 page graph | 只按文件格式契约解析磁盘字节，不调用引擎代码；检查 page 0、越界、重复引用、泄漏、顺序、separator | 引擎自己证明自己 |
| Property / fuzz | Proptest 随机操作序列；10 个 public-API fuzz target；固定 seed、记录运行限时和 sanitizer | 随机边界和异常输入 |
| Shuttle DST | 确定性调度 reader / writer 交错，验证 snapshot + pin 原子性 | 并发窗口、竞态 |
| Verus | 全输入证明纯函数和状态转换契约；把证明镜像和生产代码逐字节/逐状态 pin 住 | codec、算术、顺序、生命周期 |
| Kani | 对生产代码做有界 MIR 检查，7 类、29 个 harness；工具缺失或版本不匹配就失败 | 局部 panic、溢出、越界、分支 |
| TLA+ + TLC + 缺陷注入 | 3 个 TLA+ 模块组成 2 个耦合规范，由 TLC 检查；干净模型不能有 violation；建模时内置 `Defects` 常量，按 `outcomes.json` 的声明，在拥有对应行为的模型上必须精确违反对应 invariant；不适用于该模型的 defect 必须保持无 violation（例如树结构 defect 在 `BoltCommit` 中不生效） | commit / B+tree / freelist / reader pin 协议；cursor 缺陷（ERF-005/006）由动态回归测试负责，TLA+ 模型不表达 |
| Miri / mutation | Miri 在可运行的纯逻辑和边界测试里查 UB；每周跑 mutation budget，关键函数 90%、整体 85% | 未定义行为和“没杀伤力”的测试 |
| Evidence bundle | 299 条数据集、manifest、ledger、schema、report；绑定 revision，代码变了证据就必须重生成 | 证据过期、口径漂移、不可复核 |

这里面有几个概念，我一开始也容易混：

**Model-based Testing 和 Model Checking 不是一回事。**

严格说，Model-based Testing（MBT）是用显式的行为模型来设计、生成或选择测试用例，并可用模型给出期望结果或判断输出是否正确。经典 MBT 往往还会从模型自动生成测试；我在项目里更多是用 `BTreeMap` 当可执行模型，随机生成操作同时驱动模型和 Rust 实现，属于“用模型当 oracle”的 model-based testing 用法。`page graph` 更准确地说是一个只依赖文件格式的独立解析器/校验器，不强行算作经典 MBT。

Model Checking 则是把系统抽象成状态机，在有限状态空间里穷尽探索，看会不会违反不变量。这里也要把工具分清楚：**TLA+ 是写规范的数学语言，TLC 是 TLA+ 的显式状态模型检查器**；Apalache 是 TLA+ 生态里的符号模型检查器，TLAPS 是 TLA+ 的证明系统。项目里是用 TLA+ 写 `BoltCommit` / `BoltBtree` 规范，用 TLC 跑检查，不是“TLA+ 自己去做模型检查”。

还有一个很实用的原则：**每个方法都要有明确的“对手”。**

另一个实现、一个独立模型、一个独立解析器、一个形式化状态机、一个交错调度器、一个变异器，或者一个真实用户路径。AI 负责快速生成候选实现，这些对手负责让它露馅。

**一个测试永远不可能失败，那它就不是测试，只是仪式。**

### 5. 这段开发里，我真正学到的技术点

技术细节很多，挑几个我觉得最有价值的。

#### 存储格式和恢复：先尊重字节，再谈抽象

bbolt 兼容不是一句口号，是字节级约束：

- page header、branch/leaf element、meta page、bucket header 的布局和大小；
- little-endian 字段、page flags、overflow span、page id；
- FNV-1a meta checksum、meta 0 / meta 1 交替选择、最高有效 txid；
- copy-on-write、freelist 的 free / pending / released；
- commit 顺序：数据页和 freelist → data sync → 文件增长处理 → meta 写入 → meta sync → 发布 `datasz` 和切换 mapping；
- meta 写入前失败要保持上一代已提交状态；torn write 后要从两个 meta slot 选有效一代；
- 就算是从非标准 slot 恢复，下一次提交也必须写非活跃物理 slot，不能覆盖唯一有效 meta。

这次最大的体会是：存储引擎的正确性，首先是对“字节和顺序”的尊重。wire codec 全部用检查过的 little-endian 解码，常量集中到单一文件，格式契约单独写，Go fixtures、独立 page graph 和恢复测试一起上。

#### Rust 所有权和零拷贝：生命周期是 API 的一部分

Go 版本可以依赖 GC 和指针，Rust 必须重新设计所有权。

最后我拍板，让 AI 按这个方案实现：

- 读事务持有一个不可变 mapping snapshot（`Arc<Mmap>`）；
- 读路径直接返回 `&'tx [u8]` 借用的 key/value；
- writer remap 安装新 snapshot，不等旧 reader；
- 旧 snapshot 因为旧事务还活着而继续有效；
- 公共句柄用 `Arc` + `parking_lot` 等内部同步，保证 `Send + Sync`；
- B+tree 用 transaction-scoped `NodeArena`、`NodeId` 和 generation，避免裸指针，并让 stale handle 失效；
- `unsafe` 只留在 mapping / arena 边界，必须有 safety comment、allowlist 检查和验证证据。

这里学到的是：Rust port 不是把 Go 逐行翻译成 Rust，所有权和生命周期设计本身就是架构。

而且“零拷贝”不只是少一次 `to_vec()`，而是一个更强的承诺：**在事务生命周期内，借用的内存始终有效，writer remap 不会把读者脚下的内存换掉。**

#### B+tree 和事务：机制要能跟参考实现逐项对上

引擎这块，我踩过的具体坑更多：

- live node engine：`node` 管 put / del / split / rebalance / collapse，`cursor` 管 page/node stack 遍历，`bucket` 负责惰性物化，`tx` 管提交和递归 spill；
- split / merge / rebalance 的阈值、parent separator、key-adjacent sibling 选择；
- merge 后 survivor 必须重写；
- 节点被移除或 root collapse 时，页面必须归还，而且只归还一次；
- cursor 的边界规则：`seek` 到 leaf 末尾要继续到下一叶，空叶要跳过，删除后位置要保持；
- per-bucket `fill_percent`、sequence、nested bucket、inline bucket、batch coalescing 和 stats；
- `Tx::write_to` / `copy_file` 的 snapshot 语义。

最大的收获是：不能只看“结果对不对”，还要看“机制是不是和参考实现同构”。一个 placeholder separator 最后可能被覆盖，但它在写入前就制造了 page-0 引用；一个 survivor 没标脏，可能整棵子树都丢了。后来靠 arena mechanic tests、page graph、10,000 次 `BTreeMap` 对照和 Go replay，才把这些机制一层层钉住。

#### 并发、崩溃和持久化：边界条件比正常路径重要

存储引擎最容易被低估的就是这些：

- 单 writer、多 reader；
- 跨进程文件锁和 timeout；
- 读事务的 snapshot 和 reader pin 必须是原子步骤；
- 锁顺序固定，比如 `rwlock → meta_lock → current_mapping → meta0/meta1 → freelist`；
- commit-time remap 失败要中止事务、保留上一代 mapping；
- `no_sync` / `no_grow_sync` / `read_only` 的组合语义要明确；
- 用 failpoint 和 power-loss schedule 注入写失败、sync 失败、resize 失败、写丢失；
- 测试钩子只能在 `cfg(test/debug_assertions)` 下，不能泄漏到 release；
- close 要等未完成事务、释放文件锁，而且本身要幂等。

一句话：**“返回了 Ok”不代表持久化完成。** 写入顺序、sync 边界、失败注入和 remap 发布时机，才是事务语义真正的骨架。

#### 兼容性和 API：边界要能被机器检查

“兼容 bbolt v1.4.0”这件事，最后被拆成很多可检查的东西：

- 固定 bbolt version 和 commit；
- 生成导出符号 ledger，确保 241 个符号都有分类；
- 282 个参考入口点的 parity matrix；
- API surface snapshot，防止意外破坏公开签名；
- 文档覆盖检查，每个导出项和生产 struct/field 都要有 rustdoc；
- 显式记录 bounded deviation，例如 strict mode 返回 `Error::CheckFailed` 而不是 panic、`Info` 报告映射长度而不是 Go 的指针地址；
- 区分 Cargo package 名 `boltdb-rs` 和 import 名 `boltdb`，文档和示例里禁止出现 `boltdb_rs`。

我现在觉得，兼容性不是一个形容词，而是一份带边界的声明。一旦说兼容，就要能回答：兼容哪个版本？哪些 API？哪些行为？哪些不兼容是故意的？谁证明？

#### 工程和文档：把结果变成可复核、可阅读的东西

最后是几件看起来不酷，但我越做越觉得重要的事：

- 跨模块常量单一事实来源；
- 参考符号 ledger 由脚本生成，避免手写列表漂移；
- CI 覆盖 Linux、macOS、Windows 和多种工具链；
- manifest 固定 bbolt revision、Rust revision、工具版本和数据集 hash；
- 外部用户不读实现源码，也能跑 Go/Rust 等价验证；
- 每条 LLM 辅助产物记录 provenance；
- 技术文档之外，再按普通用户阅读路径做一次 UX 审校。

文档也是接口的一部分。一个正确但用户走不通的 API，和一个错误但测试没抓到的实现，本质上都是失败。

### 6. 成本：我后来怎么用好模型和便宜模型

我后来越来越觉得，不是所有任务都该上最贵的模型，也不是为了省钱牺牲正确性。

我自己的做法是按任务分层：

| 任务 | 更适合的模型 | 原因 |
|---|---|---|
| Spec、架构取舍、协议边界 | 强模型 | 错一次，返工成本远高于 token 成本 |
| 复杂并发、恢复、格式、形式化建模 | 强模型 + 人工确认 | 需要长上下文、抽象推理和反例意识 |
| 难题调试、失败根因分析 | 强模型 / specialist | 要多轮假设和证据推理 |
| 代码探索、搜索、文件定位 | 便宜模型 / explore agent | 可并行、可验证、失败代价低 |
| 机械移植、样板、测试脚手架 | 便宜模型 | 结构化程度高，编译和测试能快速纠错 |
| 文档草稿、术语整理、初步 review | 便宜模型 | 后面有人审和 contract test 兜底 |
| 最终正确性裁决 | 确定性工具 + 人工门禁 | 不让任何模型给自己打分 |

说白了就是：**贵模型用来减少错误决策，便宜模型用来扩大探索和产出，验证系统用来决定能不能合并。**

不要把贵模型浪费在机械劳动上，也别让便宜模型在没有验证的情况下自证正确。最划算的组合往往是：

> 便宜的候选生成 + 独立的、确定性的、强验证系统。

成本也不只是钱，还有时间、注意力、review 带宽和上下文窗口。我尽量用文件检索、确定性测试、缓存证据、并行搜索和 stop condition 控制探索成本；用 evidence ledger 和固定命令，避免每次重新做一遍同样的推理。

我觉得最该跟踪的指标不是“花了多少 token”，而是：**每得到一次可验证、可合并的变更，综合成本是多少。**

---

## 最后我觉得留下了什么

先看几个数字。

2026 年 12 月 1 日那次 DX 审计时：48 个 `todo!()`、26 个测试、README 示例编译不过、getting-started 是空文件。

到 12 月 19 日：

- 553 个公开测试通过；
- 47 个 Rust 集成测试文件；
- 10 个结构化 fuzz target；
- 92 条 Verus 证明；
- 7 类、29 个 Kani harness；
- 3 个 TLA+ 模块，2 个耦合模型，由 TLC 检查，含 7 类 defect 注入；
- 299 条 Go/Rust 等价数据集；
- 241 个导出符号全部有分类，282 个参考入口点全部有映射；
- 384 个任务全部关闭。

但我觉得更值钱的是那些“看不见”的资产：

- 每个 bug 最后都变成了一个 regression test；
- 每次小页测试没到达多层树，变成了强制断言 `depth >= 2` 的 regime；
- 每次差分 mismatch，变成了最小 replay corpus；
- 每次并发窗口，变成了 Shuttle deterministic schedule；
- 每次模型没覆盖，变成了 defect matrix 的一行；
- 每次文档和 API 不一致，变成了 documentation contract test；
- 每次 evidence 过期，变成了 revision freshness guard；
- 每次 LLM 评审缺席，变成了 `missing coverage` 记录。

这就是我说的“复利”：

> 每一个被发现的问题，不只是被修掉，而是变成未来不会再悄悄回来的验证能力。

当然，这套东西也有边界。

形式化证明只证明它声明的不变量：Verus 不覆盖真实文件 I/O，Kani 是有界的，TLC 是在有限参数、有限状态模型上做检查（不是对任意无限状态做证明），fuzz 是采样。Go oracle 也只是一个固定版本的行为真值。它们能显著减少某类错误，但替代不了领域知识、设计判断和真实世界测试。

文档和 Spec 也会漂移。AI 很会写“看起来合理但和代码不一致”的话，所以文档也要有链接检查、示例检查、符号覆盖检查和最后的用户视角审校。

证据维护也有成本。每次代码变了重新生成 evidence、再 commit，确实麻烦。但换来的好处很确定：当有人说“这个版本验证过了”，我可以指着一个 commit 和一份报告说，这是哪个 revision、用了哪个工具、跑了哪些数据、结果是什么。

对存储引擎来说，这种可复核性比“开发速度快一点”重要。

---

## 给想用 AI 做工程的人：我会先做这几件事

如果你也想在团队里用 AI 写代码，我会建议从下面这些开始。不是都做完才能动手，而是越早做越省心。

1. **先写清楚边界和不做什么。** 兼容哪个版本、哪些 API、哪些行为故意不兼容，写进 spec 或 contract。不要让 AI 自己猜范围。

2. **先让 AI 当用户走一遍流程。** 照着 README 复制代码、编译、跑一遍、打开文档。很多问题不用读源码就能暴露出来。

3. **每个 bug 先写一个能红的测试。** 没看到它失败过，就不算真的验证过。AI 很容易给已经写好的代码补“看起来合理”的测试。

4. **找一个独立的对手。** 另一个实现、一个 `BTreeMap` 模型、一个独立解析器、一个 Go oracle，或者一个真实用户路径。别只让实现自己证明自己。

5. **让测试真的到达问题状态。** 像小页 regime 一样，强制断言 `depth >= 2`、`leaf_page_n >= 3`。覆盖不是看行数，是看有没有走到会出错的地方。

6. **给不同风险选不同工具。** 纯逻辑用 Verus，有界分支用 Kani，协议和并发用 TLA+ + TLC / DST，采样用 property / fuzz，兼容性用 Go diff。别指望一种工具包打天下。

7. **让形式化模型证明自己不是空转。** 给它注入已知 bug，看能不能抓到；让 proof mirror 和生产代码 pin 在一起；工具缺失或版本不符就 fail closed。

8. **证据要绑定 revision。** 代码变了，报告就不能还是旧的。门禁不能因为没装工具就静默跳过。

9. **多模型交叉评审，但别投票。** 同上下文不同角色、不同 provider 能跑就跑；跑不了就老实写 missing coverage。最后让 owner 做决定。

10. **好模型和便宜模型分开用。** 强模型做难且不可逆的判断，便宜模型做可批量、可验证的活。验证系统才是最终裁判。

11. **把每个坑变成资产。** 一次 bug 换一个 regression，一次 mismatch 换一个 corpus，一次并发问题换一个 deterministic schedule。时间长了，验证系统会比你更懂这个项目。

12. **文档也要当接口来做。** 示例能编译、链接不坏、术语一致，最后再按普通用户阅读路径审一遍。

---

## 附：术语，按人话解释

| 术语 | 介绍 | 在 boltdb-rs 里怎么用 |
|---|---|---|
| AI Native | 把 AI 当成工程流程的一等参与者，不是偶尔用来补代码 | AI 参与 spec、实现、评审、测试、文档，但服从同一套门禁 |
| Spec-driven Development（SDD） | 先写清楚规格，再按规格做计划、拆任务、实现和验证 | `spec.md` → `plan.md` → `tasks.md` → 验收证据 |
| Constitution | 项目的最高工程约束，类似“不可违反的项目宪法” | 约束 API、文件格式、测试、panic、unsafe、文档 |
| Context Engineering | 有意识地组织给模型的上下文 | 用仓库文档、契约、证据代替聊天记忆 |
| Agent / Subagent | 某个角色、某段上下文里的 AI 实例 | explore、librarian、plan、review、Oracle 等 |
| 多 Provider / Cross-model Review | 用不同模型供应商或不同模型实例交叉审查 | 实现者与评审者分离；能跑就跑，跑不了记缺口 |
| Outside Voice | 独立于主流程的“外部第二意见” | 尝试让 Claude Code 独立评审；不可用时记 missing coverage |
| Verification Asymmetry（验证非对称性） | 工程上的说法，不是标准术语：生成代码便宜，验证正确性昂贵；通过测试只增加有限信心，一个反例就能推翻全称结论 | 用差分、形式化、fuzz、page graph 和 freshness 门禁替代“相信模型” |
| Model-based Testing（MBT） | 用显式的行为模型来设计、生成或选择测试，并可用模型判断输出是否符合预期；经典 MBT 可自动从模型生成用例，也可把模型当 oracle | 项目里用 `BTreeMap` 作为可执行模型/oracle，随机操作对照 + reopen；page graph 算独立解析器/校验器，不强行归入经典 MBT |
| TLA+ | 一种基于集合论和时序逻辑（Temporal Logic of Actions）的数学规范语言，适合描述并发和分布式系统的状态与转换；它是写规范的语言，本身不是代码，也不直接做检查 | 项目用 TLA+ 写 `BoltCommit`、`BoltBtree` 等规范，把 commit、B+tree、freelist、reader pin 的隐藏状态变成可检查的模型 |
| TLC | TLA+ 的显式状态模型检查器：给有限模型，枚举可达状态，检查不变量/时序性质，违反时给出逐步反例；不是定理证明器，不能处理无限状态空间 | 项目用 pinned 的 `tla2tools.jar` 跑 TLC，检查干净模型和 7 种 defect 注入模型 |
| Apalache / TLAPS | Apalache 是 TLA+ 的符号模型检查器，用 SMT 做有界检查；TLAPS 是 TLA+ 的证明系统，可做演绎证明 | 本项目主要用 TLC；知道这两条路线存在，避免把“TLA+”和“TLC”混成一件事 |
| Model Checking（模型检查） | 把系统抽成状态机，在有限状态空间里穷尽探索是否违反不变量；TLA+ 负责写规范，TLC/Apalache 负责检查 | 项目用 TLA+ + TLC 检查 `BoltCommit` / `BoltBtree` 规范，不是 TLA+ 语言自己做检查 |
| Theorem Proving（定理证明） | 用逻辑证明覆盖所有输入，不只是采样 | Verus 用 Rust ghost code 写规格和证明，由 SMT 求解器检查；项目用它证明 codec、算术和状态转换等可验证部分 |
| Bounded Model Checking | 把循环展开到某个界限，检查该界限内的执行是否违反断言/性质；有界，不等于对任意输入或任意执行步数都成立 | Kani 基于 CBMC 对 Rust 生产代码做有界检查；项目有 7 类、29 个 harness |
| Differential Testing | 把同一输入同时跑在两个实现上，比较输出 | Rust vs Go 的 replay / interop |
| Cross-implementation Differential Testing | 用两个独立实现的逐步结果互相校验，不只看最终状态 | Go bbolt 作 oracle；双向文件、逐步 replay、错误类别和 `Tx.Check` 对比 |
| Delta Debugging / Counterexample Reduction | 测试失败后自动缩小输入，留下最小复现 | replay 首次 mismatch 时按操作边界缩小，写进 corpus |
| Replay Corpus | 把历史失败序列永久保存，每次修改后重放 | 所有最小差分失败样本都成为长期回归 |
| Property-based Testing | 随机生成大量输入，检查应始终成立的性质 | Proptest 随机生成操作序列，对照 `BTreeMap` 并 shrink |
| Fuzzing | 用大量变异输入找崩溃、panic 或错误行为 | 10 个 public-API fuzz target |
| DST | Deterministic Simulation Testing，确定性模拟测试：控制调度和随机性，让并发场景可重复、可缩小 | 项目用 Shuttle 探索 reader/writer 交错调度，检查 snapshot + pin 原子性 |
| Mutation Testing | 故意改代码，看测试能不能发现 | 每周 mutation budget，防止测试“没有杀伤力” |
| Regime / Test Regime | 项目内术语，不是通用标准名词：用一组固定输入参数构造压力场景，确保测试真的进入目标状态 | merge / deep / prepend 小页 regime，强制断言多层树和多个叶子页 |
| Fail-closed | 门禁缺失或失败时默认拒绝，而不是默认通过 | Kani 缺失、版本不匹配、证据过期都失败 |
| Provenance | 产物来源记录：谁、用什么模型、什么版本、什么任务、谁审核 | LLM 辅助代码在 ledger 里记录 model / prompt / reviewer |
| Evidence Bundle | 可复核的验证证据包 | 299 条数据集、manifest、ledger、report、fuzz 结果 |
| Freshness / Staleness | 证据是不是还对应最新代码 | manifest 绑定 revision，旧 revision 证据自动失败 |
| Model Tiering / Model Routing | 强模型用在高风险推理，便宜模型用在可批量、可验证的活 | spec/架构/难调试用强模型，探索/样板/文档草稿用轻量模型，最终由门禁裁决 |

---

## 结语

这个项目让我改变最大的，不是“AI 能写多少 Rust”，而是对工程流程的理解：

> AI Native 的核心不是生成，而是约束。
>
> 不是让模型替我思考，而是把我的思考变成可以执行、可以检查、可以复核的工件。

从 2020 年的空仓库，到 2024–2025 年的手工摸索，再到 2026 年的系统化 Spec 与验证体系，最大的跃迁不是代码量，而是方法：

- Spec 把人的判断固化下来；
- 测试把行为固化下来；
- 形式化证明把关键不变量固化下来；
- evidence bundle 把“验证过”固化下来；
- 多 provider / 多角色评审把“可能的盲点”变成可追踪的记录。

当这些基础设施存在时，AI 才真正从“代码补全工具”变成工程系统的一部分。它可以快速试错、并行探索、生成候选实现，但最终的自信不来自它的语气，而来自那条从需求到证据的链路。

2026/12/19
