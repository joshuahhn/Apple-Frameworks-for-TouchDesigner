# Vision Flow TOP

**English** | [繁體中文](#繁體中文)

## English

Produces an **optical flow (motion vector field)** from consecutive frames of the input TOP using Apple Vision's `VNGenerateOpticalFlowRequest` (`VNGenerateOpticalFlowRequestRevision2`).
**The macOS alternative to TouchDesigner's Windows+NVIDIA-only Optical Flow TOP**, designed to work directly with downstream operators such as `particlesGpu`.

### Output & Units

- **Direction**: **Forward flow (`prev → cur`)**. Moving right produces `+R`, moving up produces `+G` (`+y Up`), consistent across all unit modes and regardless of `Flip Image Vertically`.
- **`Output = Visualize (Color)` (default)**: RGBA8 colour visualisation (hue = screen-space direction, brightness = speed, auto-scaled per frame).
- **`Output = Flow Vectors (RG32Float)`**: 2-channel `RG32Float` texture (`R = dx`, `G = dy`, all `+y Up`):

| Output Units | Formula | Notes |
|---|---|---|
| **Optical Flow TOP (Width/s, +y Up)** *(default)* | `R = (dx / (W * dt)) * GainX`<br>`G = (sdy / (W * dt)) * GainY` | Both axes divided by image width `W` and elapsed time `dt` (s). Matches native Optical Flow TOP & `particlesGpu`. Outputs `0` when `dt <= 1e-6` or non-finite to prevent `NaN`/`Inf`. |
| **UV (Normalized, +v Up)** | `R = (dx / W) * GainX`<br>`G = (sdy / H) * GainY` | Per-analyzed-pair displacement normalised by resolution (`+v` up). |
| **Pixels (+y Up)** | `R = dx * GainX`<br>`G = sdy * GainY` | Displacement in pixels (`+y` up). |

Where `sdy = flip ? -dy : dy` aligns Vision's vertical axis with TouchDesigner's `+y Up` screen coordinates.

### Timing (`dt`)

- **`Manual Timing = Off` (default)**: `dt` is measured automatically using `std::chrono::steady_clock` between submitted frames.
- **`Manual Timing = On`**: Drive `Timestamp` (seconds) with `absTime.seconds` or your movie's playback timestamp for offline / non-realtime or frame-locked workflows:
  - Identical `Timestamp` values are skipped (no redundant submission).
  - Backward jumps (seek / loop) automatically reset the previous frame cleanly without spikes or `NaN`/`Inf`.

### Parameters

| Name | Description |
|---|---|
| Active | Analysis On/Off. Toggling resets the previous frame. |
| Accuracy | Low (Fast) / Medium *(default)* / High / Very High (Slow). Higher is slower. |
| **Output** | **Visualize (Color)** *(RGBA8, default)* / **Flow Vectors (RG32Float)** *(for downstream use)* |
| **Output Units** | **Optical Flow TOP (Width/s, +y Up)** *(default)* / **UV (Normalized, +v Up)** / **Pixels (+y Up)** |
| **Gain** | XY multiplier for flow vectors *(default `1.0, 1.0`, slider `0.0–5.0`)*. Applies immediately even on paused input. |
| Manual Timing | Toggle manual timestamping *(default Off)*. |
| Timestamp | Input timestamp in seconds *(default `0.0`, enabled only when `Manual Timing` is On)*. |
| Flip Image Vertically | Flip the downloaded texture for Vision *(default On)*. Output row order and `+y Up` sign stay consistent either way. |

### Info CHOP

5 channels: `executes`, `submits`, `analyzes`, `analyze_ms`, `dt` (elapsed seconds between the last analyzed frame pair).

### When the picture looks black / tuning magnitude

**Quickest preview: keep `Output` on `Visualize (Color)`.** Switch to `Flow Vectors (RG32Float)` when feeding downstream operators (e.g. `particlesGpu`, Displace TOP, shaders).

Raw optical flow (`Flow Vectors`) is a signed motion vector field, so looking dark or black is normal when:

1. **The input is static or paused**: zero motion produces `0` (black), and a still TOP only cooks once so no frame pair exists yet. Feed a playing Movie File In, camera, or animated TOP.
2. **Values are small or negative**: use `Gain` directly on the TOP, or inspect signed values with a **Math TOP** (`×N` then `+0.5` offset) or **TOP to CHOP**.
3. **Vision attenuation on fast motion**: Apple Vision's dense optical flow estimator naturally smooths/attenuates large per-frame displacements (observed in TouchDesigner `2025.33550` testing: direction and unit conversion are exact, while raw Vision pixel displacement is lower than ground truth on fast-moving shapes). Increase `Gain` or `Accuracy` if stronger force response is needed.

### Implementation Notes

- Runs `VNGenerateOpticalFlowRequestRevision2` asynchronously on a worker thread so TouchDesigner's main cook thread stays non-blocking.
- Skips redundant CPU copies and GPU `uploadBuffer` calls when no new result serial is ready.
- Changing `Output`, `Output Units`, or `Gain` immediately reformats the last raw flow on the worker thread without re-running Vision (works even on a paused input).
- Retains `OP_SmartRef<OP_TOPDownloadResult>` directly for the previous frame (zero-copy previous frame storage).
- Automatically resets the previous frame on resolution change, `Active` toggle, input TOP swap/disconnect (`opId`), `Flip` toggle, `Manual Timing` toggle, or backward `Timestamp` jump.
- Reports Vision / `CVPixelBuffer` errors and warnings directly on the TOP node (`getErrorString()` / `getWarningString()`).

### Build

```zsh
cd VisionFlow && ./build.sh   # → build/VisionFlowTOP.plugin
```

If your installed TouchDesigner build uses a different SDK `common` version than `common/td_app.sh` expects:

```zsh
cd VisionFlow && TD_APP=/Applications/TouchDesigner.app TD_ALLOW_OTHER_COMMON=1 ./build.sh
```

---

## 繁體中文

從輸入 TOP 的連續影格計算**光流（Optical Flow，動態向量場）**，底層採用 Apple Vision 的 `VNGenerateOpticalFlowRequest`（`VNGenerateOpticalFlowRequestRevision2`）。
此插件為 TouchDesigner 內僅限 Windows + NVIDIA 的 **Optical Flow TOP** 之 macOS 替代方案，並可直接對接 `particlesGpu` 等下游客戶端。

### 輸出與單位

- **方向定義**：**正向光流（Forward Flow，`prev → cur`）**。向右移動為 `+R`，向上移動為 `+G`（`+y Up`）；三種單位模式及 `Flip Image Vertically` 開關切換下皆保持一致。
- **`Output = Visualize (Color)`（預設）**：RGBA8 色彩可視化（色相 = 畫面空間方向、亮度 = 速度，每格自動縮放）。
- **`Output = Flow Vectors (RG32Float)`**：雙通道 `RG32Float` 向量場（`R = dx`、`G = dy`，統一為 `+y Up`）：

| Output Units | 換算公式 | 說明 |
|---|---|---|
| **Optical Flow TOP (Width/s, +y Up)** *（預設）* | `R = (dx / (W * dt)) * GainX`<br>`G = (sdy / (W * dt)) * GainY` | R 與 G 均除以影像寬度 `W` 與實測時間差 `dt`（秒），對齊原生 Optical Flow TOP 與 `particlesGpu`。當 `dt <= 1e-6` 或非有限值時輸出 `0` 以防 `NaN`/`Inf`。 |
| **UV (Normalized, +v Up)** | `R = (dx / W) * GainX`<br>`G = (sdy / H) * GainY` | 以解析度正規化的單次位移（`+v` 向上）。 |
| **Pixels (+y Up)** | `R = dx * GainX`<br>`G = sdy * GainY` | 以像素為單位的位移（`+y` 向上）。 |

其中 `sdy = flip ? -dy : dy`，確保不論 `Flip` 開關狀態如何，Y 軸方向皆與 TouchDesigner 的 `+y Up` 座標系一致。

### 時間差（`dt`）機制

- **`Manual Timing = Off`（預設）**：自動以 `std::chrono::steady_clock` 單調時鐘計算兩次送檢影格之間的實際經過時間 `dt`。
- **`Manual Timing = On`**：可將 `absTime.seconds` 或影片播放時間戳（秒）綁定至 `Timestamp`，適用於離線非即時輸出或與影片同步：
  - 重複的 `Timestamp` 會自動跳過，不重複送出分析。
  - 時間戳倒轉（例如 seek 或 loop 回頭）會自動重置前幀，避免產生異常尖峰或 `NaN`/`Inf`。

### 參數一覽

| 參數名稱 | 說明 |
|---|---|
| Active | 開啟／關閉分析；切換時自動重置前幀。 |
| Accuracy | Low (Fast) / Medium *（預設）* / High / Very High (Slow)；精度愈高耗時愈長。 |
| **Output** | **Visualize (Color)** *（RGBA8，預設）* / **Flow Vectors (RG32Float)** *（供下游節點使用）* |
| **Output Units** | **Optical Flow TOP (Width/s, +y Up)** *（預設）* / **UV (Normalized, +v Up)** / **Pixels (+y Up)** |
| **Gain** | XY 輸出倍率 *（預設 `1.0, 1.0`，滑桿 `0.0–5.0`）*；即使畫面靜止亦會即時生效。 |
| Manual Timing | 啟用手動時間戳模式 *（預設 Off）*。 |
| Timestamp | 手動輸入時間戳（秒）*（預設 `0.0`，僅於 `Manual Timing = On` 時啟用）*。 |
| Flip Image Vertically | 送入 Vision 前是否上下翻轉影像 *（預設 On）*；開或關皆會維持正確輸出行序與 `+y Up` 方向。 |

### Info CHOP

提供 5 條 channel：`executes`、`submits`、`analyzes`、`analyze_ms`、`dt`（最近一次比對的 `prev → cur` 實際時間差，單位為秒）。

### 畫面偏黑與幅度調整說明

**快速預覽請保持 `Output = Visualize (Color)`。** 需要將向量場送往 `particlesGpu`、Displace TOP 或 Shader 時，再切至 `Flow Vectors (RG32Float)`。

原始光流（`Flow Vectors`）為帶正負號的向量場，畫面看起來偏暗或全黑屬正常現象：

1. **輸入靜止或暫停**：無位移時輸出為 `0`（全黑）；靜態圖片只會 cook 一次，無法構成前後影格對。請輸入播放中的影片、攝影機或動態畫面。
2. **數值偏小或為負值**：可直接調高節點上的 `Gain`，或接 **Math TOP**（先乘倍率再 `+0.5` 位移）觀察正負方向，亦可接 **TOP to CHOP** 讀取數值。
3. **快速移動時的 Vision 幅度衰減**：於 TouchDesigner `2025.33550` 實機驗證中，正向方向與單位換算皆準確無誤，但 Apple Vision 的稠密光流演算法對大單幀位移會有固有平滑衰減；如用於 `particlesGpu` 需要較強推力，可調高 `Gain` 或改用較高的 `Accuracy`。

### 實作重點

- 以背景執行緒非同步執行 `VNGenerateOpticalFlowRequestRevision2`（GPU / ANE），不阻塞 TouchDesigner 主 cook 執行緒。
- 比對 `myUploadedSerial`，無新分析結果時跳過冗餘 CPU 拷貝與 GPU `uploadBuffer`。
- 切換 `Output`、`Output Units` 或調整 `Gain` 時，於背景執行緒直接以最近一次原始光流重新格式化輸出，無需重跑 Vision（靜態畫面亦會即時更新）。
- 直接保留 `OP_SmartRef<OP_TOPDownloadResult>` 作為前幀緩衝，避免每格全幀 CPU 複製。
- 解析度變更、`Active` 切換、輸入 TOP 更換或斷開（比對 `opId`）、`Flip` 切換、`Manual Timing` 切換、或 `Timestamp` 倒跳時，皆會自動重置前幀。
- Vision 與 `CVPixelBuffer` 錯誤／警告會直接透過節點的 `getErrorString()` / `getWarningString()` 回報。

### 編譯方式

```zsh
cd VisionFlow && ./build.sh   # → build/VisionFlowTOP.plugin
```

若本機安裝的 TouchDesigner 版本與 `common/td_app.sh` 預期的 SDK `common` 版本不同，可指定 `TD_APP` 與 `TD_ALLOW_OTHER_COMMON=1`：

```zsh
cd VisionFlow && TD_APP=/Applications/TouchDesigner.app TD_ALLOW_OTHER_COMMON=1 ./build.sh
```
