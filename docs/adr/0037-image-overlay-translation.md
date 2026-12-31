# ADR-0037：截图原图嵌入翻译与批量翻译契约

- 状态：已采纳
- 日期：2026-12-31
- 关联：ADR-0011（截图流程）、ADR-0012（贴图）

## 背景

截图翻译（⌘T）目前把 OCR 识别出的文字整体送进翻译窗口查看，无法把译文直接嵌入原图对应位置。
业内有三条路线：
1. 云端一体图片翻译 API（百度 `paste=1`、有道等）：绑定单一厂商、单独收费、返回死位图、延迟 2～4 秒、整图上传隐私差；
2. 本地神经网络 Inpainting（CoreML 跑 LaMa 等）：单模型 50～200 MB，内存与包体开销大，对桌面截图 90% 的纯色/微渐变 UI 背景过重；
3. **纯本地原生管线**：macOS 26 `Vision.RecognizeDocumentsRequest` 提取段落/表格块坐标 → 复用 MAIO 现有翻译源批量翻译 → `CoreGraphics` / `CoreImage` 局部背景采样擦除 → `CoreText` 自适应排版，直接叠加在现有贴图（`PinWindow`）上展示。

## 决定

采用路线 3，零第三方依赖：

1. **新增跨功能契约 `TranslateBatchContract`（`MAIOKit/Contracts/TranslateContracts.swift`）**：
   - 命令 ID：`translate.batch`；
   - 输入：`texts: [String]`、`timeoutSeconds: Double?`（默认 5 秒）；
   - 输出：`translations: [String]`、`serviceName: String`（实际命中的翻译源名称）。
2. **多源顺序降级与批量翻译（`FeatureTranslate`）**：
   - 整批文本合并识别源语言并按 `TargetLanguagePolicy` 决定统一的目标语言；
   - 默认取设置中排序第一的已启用翻译源，单源超时（默认 5 秒）或报错后立刻取消并顺延到下一个已启用源；
   - `VolcengineProvider`（`TextList` 按 16 条分片）、`DeepLProvider`（官方 API 按 50 条分片）走原生数组批量请求；其余翻译源默认采用安全换行打包（1 次请求），返回行数不匹配时降级为有界并发（最多 4 并发）逐条翻译。
3. **原图识别、擦除、排版与贴图集成（`FeatureScreenshot`）**：
   - 识别优先使用 macOS 26 原生 `RecognizeDocumentsRequest`（提取段落与表格单元格及单行高度），无结果或失败时回退 `TextRecognition.lines` + 纯几何聚类；
   - 像素背景采样取文字框外扩边框环：低方差用纯色或上下渐变羽化填充，高方差（照片/复杂纹路）用局部模糊 + 半透明磨砂底；前景色取框内与背景色差最大聚类并通过 WCAG ≥ 4.5 对比度校验；
   - `CoreText` 在 `[minSize, 原行高]` 区间二分查找最大合适字号，译文超出时在不碰撞邻块前提下允许小幅弹性扩框；
   - 入口：截图工具栏新增「原图翻译（⌘⇧T）」按钮，已有贴图右键菜单新增「原图翻译」；
   - 贴图体验：立刻弹出原图贴图，后台翻译完成后原地合成/切换为译图；按住空格键临时透视原图、按 `T` 切换原图/译图；显示译图时 ⌘C / ⌘S 输出高清合成译图，且实况文本层自动跟随当前显示的图，按住 ⌥ 可直接划选复制译文。

## 后果

- 修改了 `MAIOKit`（仅新增契约，不破坏现有契约）。
- 日常网页、文档、软件 UI、终端、表格截图延迟通常在 1 秒左右且零额外体积；复杂海报/漫画背景的擦除效果略逊于云端生成式 Inpainting，以半透明磨砂底保证清晰可读。
