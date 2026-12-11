# Novel Writer Studio (轻量化 ST 风格小说写作与调教系统)

一个专为**低成本大模型（DeepSeek / OpenAI 兼容接口）**打造的轻量化、模块化小说创作工作台。借鉴了 SillyTavern 的积木式 Prompt 拼装理念，但彻底砍掉繁杂冗余配置，**Windows 零依赖双击即用**。

## 核心特性

1. **文风审核入档机制 (`data/styles/pending` → `approved`)**
   * 内置 5 套风格迥异的候选文风，默认位于**待审核区**。
   * 支持在界面中直接调用 API 跑试写样张，满意后再点击**「审核通过并入档」**，正式进入可用文风库。
2. **铁律模块化分块 (`data/rules/`)**
   * 将“去 AI 味黑名单”、“说人话（禁用解剖腔/生造词）”、“慢镜头张力”、“对话潜台词”、“快节奏爽文”等写作铁律拆分为独立积木块。
   * 写作不同章节时可随时单独勾选、编辑、增删，实时预览拼装后的完整 System Prompt。
3. **配套组合预设 (`data/presets/`)**
   * 一键切换「文风 + 铁律分块组合 + 角色卡 + 二轮润色器 + 温度参数」的完整配方，也支持自定义保存新组合。
4. **双段式防翻车生成引擎（初稿 → 毒舌主编去油润色）**
   * 默认采用实测最优参数（初稿 `Temp=0.85` → 二轮去油润色 `Temp=0.65`），彻底消灭廉价模型的 AI 套话与生造语病。

## 快速启动（Windows 零依赖）

1. 在项目根目录创建 `.env` 文件（或复用上级目录的 `.tmp`），写入你的 API Key：
   ```text
   APIKEY=sk-你的DeepSeekKey
   API_BASE=https://api.deepseek.com/chat/completions
   ```
   > `.env` 与 `.tmp` 已加入 `.gitignore`，绝不会被推送到 GitHub。
2. 双击 **`start.bat`**（或在 PowerShell 中运行 `.\server.ps1`）。
3. 浏览器自动打开 `http://127.0.0.1:8787`，即可开始审核文风、勾选铁律分块、使用组合预设并生成正文。

## 目录结构

```text
novel_writer/
├── start.bat              # 一键启动脚本
├── server.ps1             # 零依赖 .NET 本地后端（管理文件读写、文风审核移动、API 代理）
├── ui/index.html          # 单文件暗色玻璃态 Web 工作台
├── data/
│   ├── styles/
│   │   ├── pending/       # 待审核文风（试写满意后一键入档）
│   │   └── approved/      # 已审核正式文风库
│   ├── rules/             # 模块化可勾选铁律分块
│   ├── polishers/         # 二轮去油润色器预设
│   ├── characters/        # 轻量化角色卡
│   └── presets/           # 配套组合预设
└── outputs/               # 本地生成的章节与样张（已忽略不入库）
```
