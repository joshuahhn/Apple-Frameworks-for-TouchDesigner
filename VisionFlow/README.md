# Vision Flow TOP

**English** | [繁體中文](#繁體中文)

## English

Produces an **optical flow (motion vector field)** from consecutive frames of the input TOP using Apple Vision's `VNGenerateOpticalFlowRequest` (`VNGenerateOpticalFlowRequestRevision2`).
**The macOS alternative to TouchDesigner's Windows+NVIDIA-only Optical Flow TOP**, designed to work directly with downstream operators such as `particlesGpu`.

### Output & Units

- **Direction**: **Forward flow (`prev → cur`)**. Moving right produces `+R`, moving up produces `+G` (`+y Up`), consistent across all unit modes and regardless of `Flip Image Vertically`.
- **Pixel Formats**:
  - `Output = Visualize (Color)` *(default)*: `RGBA8Fixed` colour visualisation (hue = screen-space direction, brightness = speed, auto-scaled per frame).
  - `Output = Flow Vectors (RG32Float)` with `Cost Output = Off` *(default)*: `RG32Float` (`R = dx`, `G = dy`).
  - `Output = Flow Vectors (RG32Float)` with `Cost Output = On`: `RGBA32Float` (`R = dx`, `G = dy`, `B = cost (0..255)`, `A = 1.0`).

| Output Units | Formula | Notes |
|---|---|---|
| **Optical Flow TOP (Width/s, +y Up)** *(default)* | `R = (dxIn / (inW * dt)) * GainX`<br>`G = (sdyIn / (inW * dt)) * GainY` | Both axes divided by input image width `inW` and elapsed time `dt` (s). Matches native Optical Flow TOP & `particlesGpu`. Outputs `0` when `dt <= 1e-6` or non-finite to prevent `NaN`/`Inf`. |
| **UV (Normalized, +v Up)** | `R = (dxIn / inW) * GainX`<br>`G = (sdyIn / inH) * GainY` | Per-analyzed-pair displacement normalised by resolution (`+v` up). |
| **Pixels (+y Up)** | `R = dxIn * GainX`<br>`G = sdyIn * GainY` | Displacement in input image pixels (`+y` up). |

Where `dxIn = dx * (inW / fw)`, `dyIn = dy * (inH / fh)`, and `sdyIn = flip ? -dyIn : dyIn`, keeping physical units and `+y Up` orientation identical whether `Keep Network Output` or `Flip Image Vertically` is On or Off.

### Keep Network Output & Cost Output

- **`Keep Network Output` (`Keepnetout`, default Off)**: Keeps Apple Vision's native ML network grid instead of upsampling back to input resolution (measured at `640×360` input: Low `96×64`, Medium `112×80`, High `160×128`, Very High `224×160`; Vision returns `TwoComponent16Half` internally). The plugin automatically decodes half-float and scales by `inW / fw` and `inH / fh` so all three unit modes remain consistent. Turning it On reduces texture bandwidth and avoids Vision's internal upsampler attenuation, giving magnitudes closer to true displacement.
- **`Cost Output (B Channel)` (`Costoutput`, default Off)**: Computes a forward-flow photometric warp residual (`0..255` integer, `255` when warped out-of-bounds, matching native Optical Flow TOP) directly on the worker thread using the exact `prev`/`cur` pair Vision analyzed. Switches `Flow` output to `RGBA32Float` `(R, G, cost, 1.0)` when enabled, and incurs zero compute/memory overhead when Off.

### Timing (`dt`)

- **`Manual Timing = Off` (default)**: `dt` is measured automatically using `std::chrono::steady_clock` between submitted frames.
- **`Manual Timing = On`**: Drive `Timestamp` (seconds) with `absTime.seconds` or your movie's playback timestamp for offline / non-realtime or frame-locked workflows:
  - Identical `Timestamp` values are skipped (no redundant submission).
  - Backward jumps (seek / loop) automatically reset the previous frame cleanly without spikes or `NaN`/`Inf`.

### Parameters

| Name | Description |
|---|---|
| Active | Analysis On/Off. Turning Off clears the output to zero once and resets the previous frame. |
| Accuracy | Low (Fast) / Medium *(default)* / High / Very High (Slow). Higher is slower. |
| **Output** | **Visualize (Color)** *(`RGBA8Fixed`, default)* / **Flow Vectors (RG32Float)** *(`RG32Float`, or `RGBA32Float` with Cost Output On)* |
| **Output Units** | **Optical Flow TOP (Width/s, +y Up)** *(default)* / **UV (Normalized, +v Up)** / **Pixels (+y Up)** |
| **Gain** | XY multiplier for flow vectors *(default `1.0, 1.0`, slider `0.0–5.0`)*. Applies immediately even on paused input. |
| Manual Timing | Toggle manual timestamping *(default Off)*. |
| Timestamp | Input timestamp in seconds *(default `0.0`, enabled only when `Manual Timing` is On)*. |
| Flip Image Vertically | Flip the downloaded texture for Vision *(default On)*. Output row order and `+y Up` sign stay consistent either way. |
| **Keep Network Output** | Output Vision's native coarse network grid *(default Off)*. Lower bandwidth and avoids upsampler attenuation. |
| **Cost Output (B Channel)** | Output photometric warp residual (`0..255`) in B channel as `RGBA32Float` *(default Off)*. |

### Info CHOP

5 channels: `executes`, `submits`, `analyzes`, `analyze_ms`, `dt` (elapsed seconds between the last analyzed frame pair; resets to `0` when inactive or disconnected).

### When the picture looks black / tuning magnitude & noise

**Quickest preview: keep `Output` on `Visualize (Color)`.** Switch to `Flow Vectors (RG32Float)` when feeding downstream operators (e.g. `particlesGpu`, Displace TOP, shaders).

Raw optical flow (`Flow Vectors`) is a signed motion vector field, so looking dark or black is normal when:

1. **The input is static or paused**: zero motion produces `0` (black), and a still TOP only cooks once so no frame pair exists yet. Feed a playing Movie File In, camera, or animated TOP.
2. **Values are small or negative**: use `Gain` directly on the TOP, or inspect signed values with a **Math TOP** (`×N` then `+0.5` offset) or **TOP to CHOP**.
3. **Vision upsampler attenuation**: with `Keep Network Output = Off`, Vision's internal upsampler attenuates fast per-frame displacements. Enable `Keep Network Output = On` for magnitudes closer to true displacement, or adjust `Gain` / `Accuracy`.
4. **Live camera sensor noise**: for noisy camera feeds, add a light **Blur TOP** before Vision Flow, or filter downstream using the B-channel `Cost Output` together with a small soft deadzone.

### Implementation Notes

- Runs `VNGenerateOpticalFlowRequestRevision2` asynchronously on a worker thread so TouchDesigner's main cook thread stays non-blocking.
- Skips redundant CPU copies and GPU `uploadBuffer` calls when no new result serial is ready.
- Changing `Output`, `Output Units`, `Gain`, or `Cost Output` immediately reformats the last raw flow on the worker thread without re-running Vision (works even on a paused input).
- Retains `OP_SmartRef<OP_TOPDownloadResult>` directly for the previous frame (zero-copy previous frame storage).
- **Disconnect (`!top`) and `Active = Off` zero-clear**: uses a mutex-protected `myGeneration` counter to discard stale in-flight worker results and block static reformat from resurrecting old frames. Uploads a single zero frame (`1×1` on disconnect to release large textures; last uploaded resolution on `Active = Off` with input connected; `(0,0)` for `RG32Float`, `(0,0,0,1)` for `RGBA32Float`, `(0,0,0,255)` for `RGBA8Fixed`), then skips redundant uploads on subsequent cooks while resetting `dt` and previous-frame state.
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
- **輸出 Pixel Format**：
  - `Output = Visualize (Color)` *（預設）*：`RGBA8Fixed` 色彩可視化（色相 = 畫面空間方向、亮度 = 速度，每格自動縮放）。
  - `Output = Flow Vectors (RG32Float)` 且 `Cost Output = Off` *（預設）*：`RG32Float`（`R = dx`、`G = dy`）。
  - `Output = Flow Vectors (RG32Float)` 且 `Cost Output = On`：`RGBA32Float`（`R = dx`、`G = dy`、`B = cost (0..255)`、`A = 1.0`）。

| Output Units | 換算公式 | 說明 |
|---|---|---|
| **Optical Flow TOP (Width/s, +y Up)** *（預設）* | `R = (dxIn / (inW * dt)) * GainX`<br>`G = (sdyIn / (inW * dt)) * GainY` | R 與 G 均除以輸入影像寬度 `inW` 與實測時間差 `dt`（秒），對齊原生 Optical Flow TOP 與 `particlesGpu`。當 `dt <= 1e-6` 或非有限值時輸出 `0` 以防 `NaN`/`Inf`。 |
| **UV (Normalized, +v Up)** | `R = (dxIn / inW) * GainX`<br>`G = (sdyIn / inH) * GainY` | 以解析度正規化的單次位移（`+v` 向上）。 |
| **Pixels (+y Up)** | `R = dxIn * GainX`<br>`G = sdyIn * GainY` | 以輸入影像像素為單位的位移（`+y` 向上）。 |

其中 `dxIn = dx * (inW / fw)`、`dyIn = dy * (inH / fh)`、`sdyIn = flip ? -dyIn : dyIn`，確保不論 `Keep Network Output` 或 `Flip Image Vertically` 開關狀態如何，物理單位與 `+y Up` 方向皆完全一致。

### Keep Network Output 與 Cost Output

- **`Keep Network Output`（`Keepnetout`，預設 Off）**：直接輸出 Apple Vision 原生 ML 網絡格點而非內部放大回輸入解析度（實測 `640×360` 輸入下：Low `96×64`、Medium `112×80`、High `160×128`、Very High `224×160`；Vision 內部回傳 `TwoComponent16Half`）。插件自動解碼半精度浮點並依 `inW / fw`、`inH / fh` 換算回輸入影像比例，維持 `Optical Flow TOP` / `UV` / `Pixels` 單位一致；開啟時可同時降低頻寬，並避開 Vision 內部 upsampler 的幅度衰減（數值更接近真實位移）。
- **`Cost Output (B Channel)`（`Costoutput`，預設 Off）**：於背景 worker 執行緒直接以 Vision 實際比對的 `prev` / `cur` 影格計算 forward-flow photometric warp residual（`0..255` 整數，越界為 `255`，對齊原生 Optical Flow TOP）。開啟時 `Flow` 模式自動輸出 `RGBA32Float` `(R, G, cost, 1.0)`；關閉時不計算亦不佔用記憶體。

### 時間差（`dt`）機制

- **`Manual Timing = Off`（預設）**：自動以 `std::chrono::steady_clock` 單調時鐘計算兩次送檢影格之間的實際經過時間 `dt`。
- **`Manual Timing = On`**：可將 `absTime.seconds` 或影片播放時間戳（秒）綁定至 `Timestamp`，適用於離線非即時輸出或與影片同步：
  - 重複的 `Timestamp` 會自動跳過，不重複送出分析。
  - 時間戳倒轉（例如 seek 或 loop 回頭）會自動重置前幀，避免產生異常尖峰或 `NaN`/`Inf`。

### 參數一覽

| 參數名稱 | 說明 |
|---|---|
| Active | 開啟／關閉分析；關閉時一次性歸零輸出並重置前幀。 |
| Accuracy | Low (Fast) / Medium *（預設）* / High / Very High (Slow)；精度愈高耗時愈長。 |
| **Output** | **Visualize (Color)** *（`RGBA8Fixed`，預設）* / **Flow Vectors (RG32Float)** *（`RG32Float`，開啟 Cost Output 時為 `RGBA32Float`）* |
| **Output Units** | **Optical Flow TOP (Width/s, +y Up)** *（預設）* / **UV (Normalized, +v Up)** / **Pixels (+y Up)** |
| **Gain** | XY 輸出倍率 *（預設 `1.0, 1.0`，滑桿 `0.0–5.0`）*；即使畫面靜止亦會即時生效。 |
| Manual Timing | 啟用手動時間戳模式 *（預設 Off）*。 |
| Timestamp | 手動輸入時間戳（秒）*（預設 `0.0`，僅於 `Manual Timing = On` 時啟用）*。 |
| Flip Image Vertically | 送入 Vision 前是否上下翻轉影像 *（預設 On）*；開或關皆會維持正確輸出行序與 `+y Up` 方向。 |
| **Keep Network Output** | 保留 Vision 原生粗格點輸出 *（預設 Off）*，可降頻寬並避開 upsampler 幅度衰減。 |
| **Cost Output (B Channel)** | 以 `RGBA32Float` 於 B 通道輸出 photometric warp residual（`0..255`）*（預設 Off）*。 |

### Info CHOP

提供 5 條 channel：`executes`、`submits`、`analyzes`、`analyze_ms`、`dt`（最近一次比對的 `prev → cur` 實際時間差，單位為秒；停用或拔線時歸零）。

### 畫面偏黑、幅度與濾噪說明

**快速預覽請保持 `Output = Visualize (Color)`。** 需要將向量場送往 `particlesGpu`、Displace TOP 或 Shader 時，再切至 `Flow Vectors (RG32Float)`。

原始光流（`Flow Vectors`）為帶正負號的向量場，畫面看起來偏暗或全黑屬正常現象：

1. **輸入靜止或暫停**：無位移時輸出為 `0`（全黑）；靜態圖片只會 cook 一次，無法構成前後影格對。請輸入播放中的影片、攝影機或動態畫面。
2. **數值偏小或為負值**：可直接調高節點上的 `Gain`，或接 **Math TOP**（先乘倍率再 `+0.5` 位移）觀察正負方向，亦可接 **TOP to CHOP** 讀取數值。
3. **Vision 內部放大衰減**：`Keep Network Output = Off` 時，Vision 內部 upsampler 會對快速單幀位移產生衰減；開啟 `Keep Network Output = On` 可獲得更接近真實位移的幅度，或依需要調整 `Gain` / `Accuracy`。
4. **即時鏡頭底噪處理**：若輸入為雜訊較明顯的實時攝影機畫面，建議於輸入前加輕微 **Blur TOP**，或在下游搭配 B 通道 `Cost Output` 與細小的 soft deadzone 濾噪。

### 實作重點

- 以背景執行緒非同步執行 `VNGenerateOpticalFlowRequestRevision2`（GPU / ANE），不阻塞 TouchDesigner 主 cook 執行緒。
- 比對 `myUploadedSerial`，無新分析結果時跳過冗餘 CPU 拷貝與 GPU `uploadBuffer`。
- 切換 `Output`、`Output Units`、`Gain` 或 `Cost Output` 時，於背景執行緒直接以最近一次原始光流重新格式化輸出，無需重跑 Vision（靜態畫面亦會即時更新）。
- 直接保留 `OP_SmartRef<OP_TOPDownloadResult>` 作為前幀緩衝，避免每格全幀 CPU 複製。
- **拔線（`!top`）與 `Active = Off` 歸零保護**：以 mutex 保護的 `myGeneration` 計數器阻擋 in-flight worker 舊結果回寫，並防止停用期間改參數觸發靜態重排令舊幀復活。拔線時一次性上載 `1×1` 全零紋理釋放舊大紋理，`Active = Off`（仍接輸入時）則沿用上次解析度一次性上載全零紋理（`RG32Float` `(0, 0)`、`RGBA32Float` `(0, 0, 0, 1)`、`RGBA8Fixed` `(0, 0, 0, 255)`），其後 cook 維持零冗餘上載，並重置 `dt` 與前幀狀態。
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
