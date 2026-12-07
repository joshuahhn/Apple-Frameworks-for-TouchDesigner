// VisionFlow TOP — TouchDesigner カスタムオペレータ(macOS / Apple Vision)
//
// 入力 TOP の連続フレームからオプティカルフロー(動きベクトル場)を生成する。
// Windows+NVIDIA 専用の Optical Flow TOP の macOS 代替。
// VNGenerateOpticalFlowRequest(Revision2 は GPU/ANE 実行)。
//
// 出力: RG32Float の 2チャンネルテクスチャ。R=dx, G=dy(すべて +y 上向きに統一)。
//   Units=OpticalFlowTOP: 幅と経過時間 dt で正規化(Width/s、Optical Flow TOP 互換)
//   Units=UV:             解像度で正規化(TD の uv 系、+v 上向き)
//   Units=Pixels:         画素単位(+y 上向き)
//
// 実装: ワーカースレッドが前フレームを保持し、前→現フレームのフローを推定。
// cook はブロックしない(結果は1〜2フレーム遅れ)。

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <Vision/Vision.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "TOP_CPlusPlusBase.h"
#include "CPlusPlus_Common.h"

using namespace TD;

namespace {

enum class FlowUnits
{
    OpticalFlowTOP = 0, // R = dx / (fw * dt) * gainX, G = sdy / (fw * dt) * gainY
    UV             = 1, // R = dx / fw * gainX,        G = sdy / fh * gainY
    Pixels         = 2, // R = dx * gainX,             G = sdy * gainY
};

struct FormatParams
{
    FlowUnits units = FlowUnits::OpticalFlowTOP;
    bool visualize = true;
    bool costOutput = false;
    float gainX = 1.0f;
    float gainY = 1.0f;

    bool operator!=(const FormatParams& o) const
    {
        return units != o.units || visualize != o.visualize ||
               costOutput != o.costOutput ||
               gainX != o.gainX || gainY != o.gainY;
    }
};

struct FrameResult
{
    std::vector<uint8_t> data;
    uint32_t width = 0;
    uint32_t height = 0;
    uint64_t serial = 0;
    OP_PixelFormat pixelFormat = OP_PixelFormat::RG32Float;
};

struct RawFlowBuffer
{
    std::vector<float> data;   // fw * fh * 2 (raw dx, dy in Vision output grid pixel units, Vision row order)
    std::vector<float> cost;   // fw * fh (0..255 photometric warp residual when Costoutput=On, else empty)
    uint32_t width = 0;        // Vision 出力グリッド幅 fw
    uint32_t height = 0;       // Vision 出力グリッド高 fh
    uint32_t inWidth = 0;      // 入力画像幅 w
    uint32_t inHeight = 0;     // 入力画像高 h
    bool flip = true;
    double dt = 0.0;           // 比較した prev→cur 間の実経過時間(秒)
};

struct PendingJob
{
    OP_SmartRef<OP_TOPDownloadResult> download;
    int accuracy = 1;
    bool flip = true;
    bool keepNetworkOutput = false;
    bool costOutput = false;
    bool resetPrev = false;
    double timestampSec = 0.0;
};

class VisionFlowTOP : public TOP_CPlusPlusBase
{
public:
    VisionFlowTOP(const OP_NodeInfo*, TOP_Context* context)
        : myContext(context), myStartTime(std::chrono::steady_clock::now())
    {
        myWorker = std::thread([this] { workerLoop(); });
    }

    ~VisionFlowTOP() override
    {
        {
            std::lock_guard<std::mutex> lock(myMutex);
            myQuit = true;
        }
        myCond.notify_all();
        if (myWorker.joinable())
            myWorker.join();
    }

    void getGeneralInfo(TOP_GeneralInfo* ginfo, const OP_Inputs*, void*) override
    {
        ginfo->cookEveryFrameIfAsked = true;
    }

    void execute(TOP_Output* output, const OP_Inputs* inputs, void*) override
    {
        myExecCount++;
        const bool active = inputs->getParInt("Active") != 0;
        const bool flip = inputs->getParInt("Flip") != 0;
        const bool keepNetOut = inputs->getParInt("Keepnetout") != 0;
        const bool costOutput = inputs->getParInt("Costoutput") != 0;
        const bool manualTiming = inputs->getParInt("Manualtiming") != 0;
        const double manualTs = manualTiming ? inputs->getParDouble("Timestamp") : 0.0;
        inputs->enablePar("Timestamp", manualTiming);

        const char* u = inputs->getParString("Units");
        const FlowUnits units = (strcmp(u, "opticalflow") == 0) ? FlowUnits::OpticalFlowTOP
                              : (strcmp(u, "pixels") == 0)      ? FlowUnits::Pixels
                                                                : FlowUnits::UV;
        const bool visualize = strcmp(inputs->getParString("Output"), "visualize") == 0;

        double gx = 1.0, gy = 1.0;
        inputs->getParDouble2("Gain", gx, gy);

        FormatParams fmt;
        fmt.units = units;
        fmt.visualize = visualize;
        fmt.costOutput = costOutput;
        fmt.gainX = std::isfinite(gx) ? (float)gx : 1.0f;
        fmt.gainY = std::isfinite(gy) ? (float)gy : 1.0f;

        const char* a = inputs->getParString("Accuracy");
        const int accuracy = (strcmp(a, "veryhigh") == 0) ? 3
                           : (strcmp(a, "high") == 0)     ? 2
                           : (strcmp(a, "medium") == 0)   ? 1 : 0;

        const OP_TOPInput* top = inputs->getInputTOP(0);
        const bool isRunning = active && (top != nullptr);

        if (!myFormatInitialized || fmt != myLastFormat) {
            std::lock_guard<std::mutex> lock(myMutex);
            myReqFormat = fmt;
            if (myFormatInitialized && isRunning)
                myReformatRequested = true;
            myFormatInitialized = true;
            myLastFormat = fmt;
            if (isRunning)
                myCond.notify_one();
        }

        auto markResetPrev = [this] {
            myNeedsResetPrev = true;
            myLastCookSeen = -1;
            myHasAcceptedManualTs = false;
        };

        if (!active) {
            if (myWasActive)
                markResetPrev();
            myWasActive = false;
        } else {
            if (!myWasActive)
                markResetPrev();
            myWasActive = true;
        }

        if (!top) {
            if (myHasInput) {
                markResetPrev();
                myLastOpId = 0;
                myHasInput = false;
            }
        } else {
            if (!myHasInput || top->opId != myLastOpId) {
                markResetPrev();
                myLastOpId = top->opId;
                myHasInput = true;
            }
        }

        if (myFlipInitialized && flip != myLastFlip)
            markResetPrev();
        myFlipInitialized = true;
        myLastFlip = flip;

        if (myManualTimingInitialized && manualTiming != myLastManualTiming)
            markResetPrev();
        myManualTimingInitialized = true;
        myLastManualTiming = manualTiming;

        // 停止(Active=Off)または入力切断(!top)時:
        // 1) Generation を進めて in-flight 結果の回写と旧キャッシュ再利用を遮断
        // 2) 帰零フレームを1回だけ上載し、以後は同サイズ・同フォーマットなら上載をスキップ
        if (!isRunning) {
            if (!myInactiveCleared) {
                {
                    std::lock_guard<std::mutex> lock(myMutex);
                    ++myGeneration;
                    myHasPending = false;
                    myPending.download.release();
                    myReformatRequested = false;
                    myClearWorkerRequested = true;
                    myResult.data.clear();
                    myErrorMsg.clear();
                    myWarningMsg.clear();
                }
                myCond.notify_one();
                myLastDtSec = 0.0f;
                myInactiveCleared = true;
                myZeroUploaded = false;
            }

            const OP_PixelFormat targetFmt = targetOutputFormat(fmt);
            const uint32_t targetW = (!top || myLastUploadW == 0) ? 1u : myLastUploadW;
            const uint32_t targetH = (!top || myLastUploadH == 0) ? 1u : myLastUploadH;
            if (!myZeroUploaded || myZeroUploadW != targetW ||
                myZeroUploadH != targetH || myZeroUploadFormat != targetFmt) {
                if (uploadZeroFrame(output, targetW, targetH, targetFmt)) {
                    myZeroUploaded = true;
                    myZeroUploadW = targetW;
                    myZeroUploadH = targetH;
                    myZeroUploadFormat = targetFmt;
                }
            }
            return;
        }

        if (myInactiveCleared) {
            myInactiveCleared = false;
            myZeroUploaded = false;
            myNeedsResetPrev = true;
        }

        bool shouldSubmit = false;
        if (manualTiming) {
            if (std::isfinite(manualTs)) {
                if (!myHasAcceptedManualTs) {
                    shouldSubmit = true;
                } else if (manualTs < myLastAcceptedManualTs) {
                    myNeedsResetPrev = true;
                    shouldSubmit = true;
                } else if (manualTs > myLastAcceptedManualTs) {
                    shouldSubmit = true;
                }
            }
        } else {
            shouldSubmit = (top->totalCooks != myLastCookSeen);
        }

        if (shouldSubmit) {
            std::unique_lock<std::mutex> lock(myMutex, std::try_to_lock);
            if (lock.owns_lock() && !myHasPending && !myBusy) {
                OP_TOPInputDownloadOptions opts;
                opts.pixelFormat = OP_PixelFormat::BGRA8Fixed;
                opts.verticalFlip = flip;
                OP_SmartRef<OP_TOPDownloadResult> dl = top->downloadTexture(opts, nullptr);
                if (dl) {
                    const double tsSec = manualTiming
                        ? manualTs
                        : std::chrono::duration<double>(
                              std::chrono::steady_clock::now() - myStartTime).count();

                    myPending.download = std::move(dl);
                    myPending.accuracy = accuracy;
                    myPending.flip = flip;
                    myPending.keepNetworkOutput = keepNetOut;
                    myPending.costOutput = costOutput;
                    myPending.resetPrev = myNeedsResetPrev;
                    myPending.timestampSec = tsSec;
                    myNeedsResetPrev = false;
                    myHasPending = true;
                    mySubmitCount++;
                    myLastCookSeen = top->totalCooks;
                    if (manualTiming) {
                        myLastAcceptedManualTs = manualTs;
                        myHasAcceptedManualTs = true;
                    }
                    lock.unlock();
                    myCond.notify_one();
                }
            }
        }

        FrameResult frame;
        {
            std::lock_guard<std::mutex> lock(myMutex);
            if (myResult.serial == myUploadedSerial || myResult.data.empty())
                return;
            frame = std::move(myResult);
            myUploadedSerial = frame.serial;
        }

        TOP_UploadInfo info;
        info.textureDesc.texDim = OP_TexDim::e2D;
        info.textureDesc.width = frame.width;
        info.textureDesc.height = frame.height;
        info.textureDesc.pixelFormat = frame.pixelFormat;
        OP_SmartRef<TOP_Buffer> buf =
            myContext->createOutputBuffer(frame.data.size(), TOP_BufferFlags::None, nullptr);
        if (!buf)
            return;
        memcpy(buf->data, frame.data.data(), frame.data.size());
        output->uploadBuffer(&buf, info, nullptr);
        myLastUploadW = frame.width;
        myLastUploadH = frame.height;
    }

    void setupParameters(OP_ParameterManager* manager, void*) override
    {
        {
            OP_NumericParameter p("Active");
            p.label = "Active";
            p.page = "Vision Flow";
            p.defaultValues[0] = 1;
            manager->appendToggle(p);
        }
        {
            OP_StringParameter p("Accuracy");
            p.label = "Accuracy";
            p.page = "Vision Flow";
            p.defaultValue = "medium";
            const char* names[] = {"low", "medium", "high", "veryhigh"};
            const char* labels[] = {"Low (Fast)", "Medium", "High", "Very High (Slow)"};
            manager->appendMenu(p, 4, names, labels);
        }
        {
            OP_StringParameter p("Output");
            p.label = "Output";
            p.page = "Vision Flow";
            p.defaultValue = "visualize";
            const char* names[] = {"flow", "visualize"};
            const char* labels[] = {"Flow Vectors (RG32Float)", "Visualize (Color)"};
            manager->appendMenu(p, 2, names, labels);
        }
        {
            OP_StringParameter p("Units");
            p.label = "Output Units";
            p.page = "Vision Flow";
            p.defaultValue = "opticalflow";
            const char* names[] = {"opticalflow", "uv", "pixels"};
            const char* labels[] = {
                "Optical Flow TOP (Width/s, +y Up)",
                "UV (Normalized, +v Up)",
                "Pixels (+y Up)"
            };
            manager->appendMenu(p, 3, names, labels);
        }
        {
            OP_NumericParameter p("Gain");
            p.label = "Gain";
            p.page = "Vision Flow";
            p.defaultValues[0] = 1.0;
            p.defaultValues[1] = 1.0;
            p.minSliders[0] = 0.0;
            p.maxSliders[0] = 5.0;
            p.minSliders[1] = 0.0;
            p.maxSliders[1] = 5.0;
            manager->appendFloat(p, 2);
        }
        {
            OP_NumericParameter p("Manualtiming");
            p.label = "Manual Timing";
            p.page = "Vision Flow";
            p.defaultValues[0] = 0;
            manager->appendToggle(p);
        }
        {
            OP_NumericParameter p("Timestamp");
            p.label = "Timestamp";
            p.page = "Vision Flow";
            p.defaultValues[0] = 0.0;
            p.minSliders[0] = 0.0;
            p.maxSliders[0] = 10.0;
            manager->appendFloat(p);
        }
        {
            OP_NumericParameter p("Flip");
            p.label = "Flip Image Vertically";
            p.page = "Vision Flow";
            p.defaultValues[0] = 1;
            manager->appendToggle(p);
        }
        {
            OP_NumericParameter p("Keepnetout");
            p.label = "Keep Network Output";
            p.page = "Vision Flow";
            p.defaultValues[0] = 0;
            manager->appendToggle(p);
        }
        {
            OP_NumericParameter p("Costoutput");
            p.label = "Cost Output (B Channel)";
            p.page = "Vision Flow";
            p.defaultValues[0] = 0;
            manager->appendToggle(p);
        }
    }

    int32_t getNumInfoCHOPChans(void*) override { return 5; }
    void getInfoCHOPChan(int32_t index, OP_InfoCHOPChan* chan, void*) override
    {
        const char* names[5] = {"executes", "submits", "analyzes", "analyze_ms", "dt"};
        float values[5] = {
            (float)myExecCount,
            (float)mySubmitCount,
            (float)myAnalyzeCount,
            myAnalyzeMs.load(),
            myLastDtSec.load()
        };
        chan->name->setString(names[index]);
        chan->value = values[index];
    }

    void getErrorString(OP_String* error, void*) override
    {
        std::lock_guard<std::mutex> lock(myMutex);
        if (!myErrorMsg.empty())
            error->setString(myErrorMsg.c_str());
    }

    void getWarningString(OP_String* warning, void*) override
    {
        std::lock_guard<std::mutex> lock(myMutex);
        if (!myWarningMsg.empty())
            warning->setString(myWarningMsg.c_str());
    }

private:
    static OP_PixelFormat targetOutputFormat(const FormatParams& fmt)
    {
        if (fmt.visualize)
            return OP_PixelFormat::RGBA8Fixed;
        return fmt.costOutput ? OP_PixelFormat::RGBA32Float : OP_PixelFormat::RG32Float;
    }

    bool uploadZeroFrame(TOP_Output* output, uint32_t w, uint32_t h, OP_PixelFormat pixelFormat)
    {
        const size_t pixelCount = (size_t)w * h;
        size_t byteSize = 0;
        if (pixelFormat == OP_PixelFormat::RGBA8Fixed) {
            byteSize = pixelCount * 4;
        } else if (pixelFormat == OP_PixelFormat::RGBA32Float) {
            byteSize = pixelCount * 4 * sizeof(float);
        } else {
            pixelFormat = OP_PixelFormat::RG32Float;
            byteSize = pixelCount * 2 * sizeof(float);
        }

        OP_SmartRef<TOP_Buffer> buf =
            myContext->createOutputBuffer(byteSize, TOP_BufferFlags::None, nullptr);
        if (!buf)
            return false;

        if (pixelFormat == OP_PixelFormat::RGBA8Fixed) {
            uint8_t* dst = (uint8_t*)buf->data;
            for (size_t i = 0; i < pixelCount; i++) {
                dst[i * 4 + 0] = 0;
                dst[i * 4 + 1] = 0;
                dst[i * 4 + 2] = 0;
                dst[i * 4 + 3] = 255;
            }
        } else if (pixelFormat == OP_PixelFormat::RGBA32Float) {
            float* dst = (float*)buf->data;
            for (size_t i = 0; i < pixelCount; i++) {
                dst[i * 4 + 0] = 0.0f;
                dst[i * 4 + 1] = 0.0f;
                dst[i * 4 + 2] = 0.0f;
                dst[i * 4 + 3] = 1.0f;
            }
        } else {
            memset(buf->data, 0, byteSize);
        }

        TOP_UploadInfo info;
        info.textureDesc.texDim = OP_TexDim::e2D;
        info.textureDesc.width = w;
        info.textureDesc.height = h;
        info.textureDesc.pixelFormat = pixelFormat;
        output->uploadBuffer(&buf, info, nullptr);
        return true;
    }

    void clearWorkerState()
    {
        myPrevDownload.release();
        myPrevW = 0;
        myPrevH = 0;
        myHasPrevTimestamp = false;
        myPrevTimestampSec = 0.0;
        myLastRawFlow.data.clear();
        myLastRawFlow.cost.clear();
        myLastRawFlow.width = 0;
        myLastRawFlow.height = 0;
        myLastRawFlow.inWidth = 0;
        myLastRawFlow.inHeight = 0;
        myLastRawFlow.dt = 0.0;
        myLastDtSec = 0.0f;
    }

    void setStatusMessages(uint64_t jobGen, const std::string& err, const std::string& warn)
    {
        std::lock_guard<std::mutex> lock(myMutex);
        if (jobGen != myGeneration)
            return;
        myErrorMsg = err;
        myWarningMsg = warn;
    }

    void workerLoop()
    {
        while (true) {
            PendingJob job;
            bool doClear = false;
            bool hasJob = false;
            bool reformatOnly = false;
            uint64_t jobGen = 0;
            FormatParams fmt;
            {
                std::unique_lock<std::mutex> lock(myMutex);
                myCond.wait(lock, [this] {
                    return myQuit || myClearWorkerRequested || myHasPending || myReformatRequested;
                });
                if (myQuit)
                    return;
                jobGen = myGeneration;
                fmt = myReqFormat;
                if (myClearWorkerRequested) {
                    myClearWorkerRequested = false;
                    doClear = true;
                }
                if (myHasPending) {
                    job = std::move(myPending);
                    myHasPending = false;
                    myReformatRequested = false;
                    hasJob = true;
                } else if (myReformatRequested) {
                    myReformatRequested = false;
                    reformatOnly = true;
                }
                myBusy = true;
            }

            if (doClear)
                clearWorkerState();

            FrameResult result;
            if (hasJob) {
                const auto t0 = std::chrono::steady_clock::now();
                analyze(job, jobGen, fmt, result);
                myAnalyzeMs = std::chrono::duration<float, std::milli>(
                                  std::chrono::steady_clock::now() - t0).count();
                myAnalyzeCount++;
            } else if (reformatOnly && !myLastRawFlow.data.empty()) {
                formatFlow(myLastRawFlow, fmt, result);
            }

            bool stale = false;
            {
                std::lock_guard<std::mutex> lock(myMutex);
                if (jobGen != myGeneration) {
                    stale = true;
                } else if (!result.data.empty()) {
                    result.serial = ++mySerial;
                    myResult = std::move(result);
                }
                if (!stale)
                    myBusy = false;
            }
            if (stale) {
                clearWorkerState();
                std::lock_guard<std::mutex> lock(myMutex);
                myBusy = false;
            }
        }
    }

    void analyze(PendingJob& job, uint64_t jobGen, const FormatParams& fmt, FrameResult& out)
    {
        if (job.resetPrev) {
            myPrevDownload.release();
            myPrevW = 0;
            myPrevH = 0;
            myHasPrevTimestamp = false;
            myLastDtSec = 0.0f;
        }
        if (!job.download)
            return;
        void* curData = job.download->getData();
        const uint32_t w = job.download->textureDesc.width;
        const uint32_t h = job.download->textureDesc.height;
        const size_t requiredBytes = (size_t)w * h * 4;
        if (!curData || w == 0 || h == 0 || job.download->size < requiredBytes) {
            setStatusMessages(jobGen, "", "VisionFlow: invalid or undersized input download buffer.");
            return;
        }

        if (myPrevW != w || myPrevH != h) {
            myPrevDownload.release();
            myPrevW = 0;
            myPrevH = 0;
            myHasPrevTimestamp = false;
            myLastDtSec = 0.0f;
        }

        @autoreleasepool {
            if (myPrevDownload && myHasPrevTimestamp) {
                const double dt = job.timestampSec - myPrevTimestampSec;
                void* prevData = myPrevDownload->getData();
                if (dt > 1e-6 && std::isfinite(dt) &&
                    prevData && myPrevDownload->size >= requiredBytes) {
                    CVPixelBufferRef cur = nullptr, prev = nullptr;
                    const CVReturn curErr = CVPixelBufferCreateWithBytes(
                        nullptr, w, h, kCVPixelFormatType_32BGRA,
                        curData, (size_t)w * 4, nullptr, nullptr, nullptr, &cur);
                    const CVReturn prevErr = CVPixelBufferCreateWithBytes(
                        nullptr, w, h, kCVPixelFormatType_32BGRA,
                        prevData, (size_t)w * 4, nullptr, nullptr, nullptr, &prev);
                    if (curErr == kCVReturnSuccess && prevErr == kCVReturnSuccess && cur && prev) {
                        VNGenerateOpticalFlowRequest* request =
                            [[VNGenerateOpticalFlowRequest alloc]
                                initWithTargetedCVPixelBuffer:cur options:@{}];
                        request.revision = VNGenerateOpticalFlowRequestRevision2;
                        request.computationAccuracy =
                            (job.accuracy == 3) ? VNGenerateOpticalFlowRequestComputationAccuracyVeryHigh
                          : (job.accuracy == 2) ? VNGenerateOpticalFlowRequestComputationAccuracyHigh
                          : (job.accuracy == 1) ? VNGenerateOpticalFlowRequestComputationAccuracyMedium
                                                : VNGenerateOpticalFlowRequestComputationAccuracyLow;
                        request.outputPixelFormat = kCVPixelFormatType_TwoComponent32Float;
                        request.keepNetworkOutput = job.keepNetworkOutput ? YES : NO;

                        VNImageRequestHandler* handler =
                            [[VNImageRequestHandler alloc] initWithCVPixelBuffer:prev options:@{}];
                        NSError* nsError = nil;
                        if ([handler performRequests:@[request] error:&nsError]) {
                            VNPixelBufferObservation* obs = request.results.firstObject;
                            std::string copyWarn;
                            if (obs && copyRawFlow(obs.pixelBuffer, w, h, job.flip, dt,
                                                   myLastRawFlow, copyWarn)) {
                                setStatusMessages(jobGen, "", copyWarn);
                                if (job.costOutput) {
                                    computeCost((const uint8_t*)prevData, (const uint8_t*)curData,
                                                w, h, myLastRawFlow);
                                } else {
                                    myLastRawFlow.cost.clear();
                                }
                                myLastDtSec = (float)dt;
                                formatFlow(myLastRawFlow, fmt, out);
                            } else {
                                setStatusMessages(jobGen, "", copyWarn.empty()
                                    ? "VisionFlow: empty or unsupported Vision flow observation."
                                    : copyWarn);
                            }
                        } else {
                            std::string msg = "VNGenerateOpticalFlowRequest failed";
                            if (nsError && nsError.localizedDescription) {
                                msg += ": ";
                                msg += nsError.localizedDescription.UTF8String;
                            }
                            setStatusMessages(jobGen, msg, "");
                        }
                    } else {
                        setStatusMessages(jobGen, "", "VisionFlow: CVPixelBufferCreateWithBytes failed.");
                    }
                    if (cur)
                        CVPixelBufferRelease(cur);
                    if (prev)
                        CVPixelBufferRelease(prev);
                }
            }
            myPrevDownload = std::move(job.download);
            myPrevW = w;
            myPrevH = h;
            myPrevTimestampSec = job.timestampSec;
            myHasPrevTimestamp = true;
        }
    }

    static void hsv2rgb(float h, float s, float v, uint8_t& r, uint8_t& g, uint8_t& b)
    {
        h = h - (float)floor(h);
        const int i = (int)(h * 6.0f) % 6;
        const float f = h * 6.0f - (float)((int)(h * 6.0f));
        const float p = v * (1 - s), q = v * (1 - f * s), t = v * (1 - (1 - f) * s);
        float rf, gf, bf;
        switch (i) {
            case 0: rf = v; gf = t; bf = p; break;
            case 1: rf = q; gf = v; bf = p; break;
            case 2: rf = p; gf = v; bf = t; break;
            case 3: rf = p; gf = q; bf = v; break;
            case 4: rf = t; gf = p; bf = v; break;
            default: rf = v; gf = p; bf = q; break;
        }
        r = (uint8_t)std::clamp(rf * 255.0f, 0.0f, 255.0f);
        g = (uint8_t)std::clamp(gf * 255.0f, 0.0f, 255.0f);
        b = (uint8_t)std::clamp(bf * 255.0f, 0.0f, 255.0f);
    }

    static inline float sampleLumaBilinear(const uint8_t* bgra, uint32_t w, uint32_t h,
                                           float x, float y)
    {
        const float xc = std::clamp(x, 0.0f, (float)(w - 1));
        const float yc = std::clamp(y, 0.0f, (float)(h - 1));
        const uint32_t x0 = (uint32_t)xc;
        const uint32_t y0 = (uint32_t)yc;
        const uint32_t x1 = std::min(x0 + 1, w - 1);
        const uint32_t y1 = std::min(y0 + 1, h - 1);
        const float fx = xc - (float)x0;
        const float fy = yc - (float)y0;

        auto lumaAt = [bgra, w](uint32_t px, uint32_t py) -> float {
            const uint8_t* p = bgra + ((size_t)py * w + px) * 4;
            return 0.114f * (float)p[0] + 0.587f * (float)p[1] + 0.299f * (float)p[2];
        };

        const float l00 = lumaAt(x0, y0);
        const float l10 = lumaAt(x1, y0);
        const float l01 = lumaAt(x0, y1);
        const float l11 = lumaAt(x1, y1);
        const float top = l00 + (l10 - l00) * fx;
        const float bot = l01 + (l11 - l01) * fx;
        return top + (bot - top) * fy;
    }

    // Forward-flow photometric warp residual (0..255, B channel 互換)。
    // 実測により Vision の keepNetworkOutput=YES は出力グリッド画素 (fw, fh) 単位で返すため、
    // 入力画像ピクセル単位への換算係数 scaleX = w/fw, scaleY = h/fh を適用してサンプリングする。
    static void computeCost(const uint8_t* prevBGRA, const uint8_t* curBGRA,
                            uint32_t w, uint32_t h, RawFlowBuffer& raw)
    {
        const uint32_t fw = raw.width;
        const uint32_t fh = raw.height;
        if (!prevBGRA || !curBGRA || w == 0 || h == 0 || fw == 0 || fh == 0 || raw.data.empty()) {
            raw.cost.clear();
            return;
        }

        const bool sameSize = (fw == w && fh == h);
        const float scaleX = sameSize ? 1.0f : ((float)w / (float)fw);
        const float scaleY = sameSize ? 1.0f : ((float)h / (float)fh);
        const float maxX = (float)(w - 1);
        const float maxY = (float)(h - 1);

        raw.cost.resize((size_t)fw * fh);
        const float* flow = raw.data.data();
        float* dstCost = raw.cost.data();

        for (uint32_t fy = 0; fy < fh; fy++) {
            const float py = sameSize ? (float)fy : (((float)fy + 0.5f) * scaleY - 0.5f);
            const float* frow = flow + (size_t)fy * fw * 2;
            float* crow = dstCost + (size_t)fy * fw;
            for (uint32_t fx = 0; fx < fw; fx++) {
                const float px = sameSize ? (float)fx : (((float)fx + 0.5f) * scaleX - 0.5f);
                const float dxIn = frow[fx * 2 + 0] * scaleX;
                const float dyIn = frow[fx * 2 + 1] * scaleY;
                const float cx = px + dxIn;
                const float cy = py + dyIn;
                if (!std::isfinite(cx) || !std::isfinite(cy) ||
                    cx < 0.0f || cx > maxX || cy < 0.0f || cy > maxY) {
                    crow[fx] = 255.0f;
                } else {
                    const float lPrev = sampleLumaBilinear(prevBGRA, w, h, px, py);
                    const float lCur = sampleLumaBilinear(curBGRA, w, h, cx, cy);
                    crow[fx] = std::round(std::clamp(std::fabs(lPrev - lCur), 0.0f, 255.0f));
                }
            }
        }
    }

    // Vision のフロー CVPixelBuffer を float2 配列にコピー。
    // keepNetworkOutput=NO  → kCVPixelFormatType_TwoComponent32Float (2C0f)
    // keepNetworkOutput=YES → outputPixelFormat は無視され kCVPixelFormatType_TwoComponent16Half (2C0h) が返る
    static bool copyRawFlow(CVPixelBufferRef flow, uint32_t inW, uint32_t inH,
                            bool flip, double dt, RawFlowBuffer& dstRaw, std::string& warnOut)
    {
        if (!flow)
            return false;
        CVPixelBufferLockBaseAddress(flow, kCVPixelBufferLock_ReadOnly);
        const uint32_t fw = (uint32_t)CVPixelBufferGetWidth(flow);
        const uint32_t fh = (uint32_t)CVPixelBufferGetHeight(flow);
        const size_t stride = CVPixelBufferGetBytesPerRow(flow);
        const OSType pixFmt = CVPixelBufferGetPixelFormatType(flow);
        const uint8_t* src = (const uint8_t*)CVPixelBufferGetBaseAddress(flow);
        bool ok = false;
        if (src && fw && fh) {
            if (pixFmt == kCVPixelFormatType_TwoComponent32Float &&
                stride >= (size_t)fw * 2 * sizeof(float)) {
                dstRaw.width = fw;
                dstRaw.height = fh;
                dstRaw.inWidth = inW;
                dstRaw.inHeight = inH;
                dstRaw.flip = flip;
                dstRaw.dt = dt;
                dstRaw.data.resize((size_t)fw * fh * 2);
                float* dst = dstRaw.data.data();
                for (uint32_t y = 0; y < fh; y++) {
                    const float* row = (const float*)(src + (size_t)y * stride);
                    memcpy(dst + (size_t)y * fw * 2, row, (size_t)fw * 2 * sizeof(float));
                }
                ok = true;
            } else if (pixFmt == kCVPixelFormatType_TwoComponent16Half &&
                       stride >= (size_t)fw * 2 * sizeof(_Float16)) {
                dstRaw.width = fw;
                dstRaw.height = fh;
                dstRaw.inWidth = inW;
                dstRaw.inHeight = inH;
                dstRaw.flip = flip;
                dstRaw.dt = dt;
                dstRaw.data.resize((size_t)fw * fh * 2);
                float* dst = dstRaw.data.data();
                for (uint32_t y = 0; y < fh; y++) {
                    const _Float16* row = (const _Float16*)(src + (size_t)y * stride);
                    float* drow = dst + (size_t)y * fw * 2;
                    for (uint32_t x = 0; x < fw; x++) {
                        drow[x * 2 + 0] = (float)row[x * 2 + 0];
                        drow[x * 2 + 1] = (float)row[x * 2 + 1];
                    }
                }
                ok = true;
            } else {
                warnOut = "VisionFlow: unsupported Vision flow CVPixelBuffer format.";
            }
        }
        CVPixelBufferUnlockBaseAddress(flow, kCVPixelBufferLock_ReadOnly);
        return ok;
    }

    static void formatFlow(const RawFlowBuffer& raw, const FormatParams& fmt, FrameResult& out)
    {
        const uint32_t fw = raw.width;
        const uint32_t fh = raw.height;
        const uint32_t inW = (raw.inWidth > 0) ? raw.inWidth : fw;
        const uint32_t inH = (raw.inHeight > 0) ? raw.inHeight : fh;
        const bool flip = raw.flip;
        if (raw.data.empty() || fw == 0 || fh == 0)
            return;

        // 実測により Vision の keepNetworkOutput=YES は出力グリッド画素 (fw, fh) 単位で返す。
        // 入力画像ピクセルへの換算係数 (inW/fw, inH/fh) を掛けることで、Keepnetout On/Off 間で
        // Optical Flow TOP / UV / Pixels 各モードの物理単位を完全一致させる。
        const double scaleX = (double)inW / (double)fw;
        const double scaleY = (double)inH / (double)fh;

        const float* src = raw.data.data();
        out.width = fw;
        out.height = fh;

        const float ySign = flip ? -1.0f : 1.0f;

        if (!fmt.visualize) {
            float su = 0.0f;
            float sv = 0.0f;
            switch (fmt.units) {
                case FlowUnits::OpticalFlowTOP:
                    if (raw.dt > 1e-6 && std::isfinite(raw.dt)) {
                        const double invInWdt = 1.0 / ((double)inW * raw.dt);
                        su = (float)(scaleX * invInWdt * (double)fmt.gainX);
                        sv = (float)(scaleY * invInWdt * (double)ySign * (double)fmt.gainY);
                    }
                    break;
                case FlowUnits::UV:
                    su = (float)((scaleX / (double)inW) * (double)fmt.gainX);
                    sv = (float)((scaleY / (double)inH) * (double)ySign * (double)fmt.gainY);
                    break;
                case FlowUnits::Pixels:
                    su = (float)(scaleX * (double)fmt.gainX);
                    sv = (float)(scaleY * (double)ySign * (double)fmt.gainY);
                    break;
            }

            if (!fmt.costOutput) {
                out.pixelFormat = OP_PixelFormat::RG32Float;
                out.data.resize((size_t)fw * fh * 2 * sizeof(float));
                float* dst = (float*)out.data.data();
                for (uint32_t y = 0; y < fh; y++) {
                    const float* row = src + (size_t)y * fw * 2;
                    const uint32_t dstY = flip ? (fh - 1 - y) : y;
                    float* drow = dst + (size_t)dstY * fw * 2;
                    for (uint32_t x = 0; x < fw; x++) {
                        drow[x * 2 + 0] = row[x * 2 + 0] * su;
                        drow[x * 2 + 1] = row[x * 2 + 1] * sv;
                    }
                }
            } else {
                out.pixelFormat = OP_PixelFormat::RGBA32Float;
                out.data.resize((size_t)fw * fh * 4 * sizeof(float));
                float* dst = (float*)out.data.data();
                const bool hasCost = (raw.cost.size() == (size_t)fw * fh);
                const float* costSrc = hasCost ? raw.cost.data() : nullptr;
                for (uint32_t y = 0; y < fh; y++) {
                    const float* row = src + (size_t)y * fw * 2;
                    const float* crow = hasCost ? (costSrc + (size_t)y * fw) : nullptr;
                    const uint32_t dstY = flip ? (fh - 1 - y) : y;
                    float* drow = dst + (size_t)dstY * fw * 4;
                    for (uint32_t x = 0; x < fw; x++) {
                        drow[x * 4 + 0] = row[x * 2 + 0] * su;
                        drow[x * 4 + 1] = row[x * 2 + 1] * sv;
                        drow[x * 4 + 2] = crow ? crow[x] : 0.0f;
                        drow[x * 4 + 3] = 1.0f;
                    }
                }
            }
        } else {
            out.pixelFormat = OP_PixelFormat::RGBA8Fixed;
            const float sx = (float)scaleX;
            const float sy = (float)scaleY;
            float maxMagSq = 0.0f;
            const size_t pixelCount = (size_t)fw * fh;
            for (size_t i = 0; i < pixelCount; i++) {
                const float dx = src[i * 2 + 0] * sx;
                const float dy = src[i * 2 + 1] * sy;
                const float m2 = dx * dx + dy * dy;
                if (m2 > maxMagSq)
                    maxMagSq = m2;
            }
            const float maxMag = sqrtf(maxMagSq);
            const float norm = std::max(maxMag * 0.5f, 1.0f);
            out.data.resize(pixelCount * 4);
            uint8_t* dst = out.data.data();
            for (uint32_t y = 0; y < fh; y++) {
                const float* row = src + (size_t)y * fw * 2;
                const uint32_t dstY = flip ? (fh - 1 - y) : y;
                uint8_t* drow = dst + (size_t)dstY * fw * 4;
                for (uint32_t x = 0; x < fw; x++) {
                    const float dx = row[x * 2 + 0] * sx;
                    const float dy = row[x * 2 + 1] * sy;
                    const float sdy = ySign * dy;
                    const float mag = sqrtf(dx * dx + dy * dy);
                    float ang = atan2f(sdy, dx) / (2.0f * (float)M_PI);
                    if (ang < 0) ang += 1.0f;
                    const float v = std::min(1.0f, mag / norm);
                    uint8_t r, g, b;
                    hsv2rgb(ang, 1.0f, v, r, g, b);
                    drow[x * 4 + 0] = r;
                    drow[x * 4 + 1] = g;
                    drow[x * 4 + 2] = b;
                    drow[x * 4 + 3] = 255;
                }
            }
        }
    }

    TOP_Context* myContext;
    std::chrono::steady_clock::time_point myStartTime;
    std::thread myWorker;
    std::mutex myMutex;
    std::condition_variable myCond;
    bool myQuit = false;
    bool myHasPending = false;
    bool myReformatRequested = false;
    bool myClearWorkerRequested = false;
    bool myBusy = false;
    uint64_t myGeneration = 0;
    PendingJob myPending;
    FormatParams myReqFormat;
    FrameResult myResult;
    uint64_t mySerial = 0;
    std::string myErrorMsg;
    std::string myWarningMsg;

    uint64_t myUploadedSerial = 0;
    uint32_t myLastUploadW = 0, myLastUploadH = 0;
    bool myInactiveCleared = false;
    bool myZeroUploaded = false;
    uint32_t myZeroUploadW = 0, myZeroUploadH = 0;
    OP_PixelFormat myZeroUploadFormat = OP_PixelFormat::Invalid;
    int64_t myLastCookSeen = -1;
    uint32_t myLastOpId = 0;
    bool myHasInput = false;
    bool myWasActive = false;
    bool myFlipInitialized = false;
    bool myLastFlip = true;
    bool myManualTimingInitialized = false;
    bool myLastManualTiming = false;
    bool myHasAcceptedManualTs = false;
    double myLastAcceptedManualTs = 0.0;
    bool myFormatInitialized = false;
    FormatParams myLastFormat;
    bool myNeedsResetPrev = false;

    OP_SmartRef<OP_TOPDownloadResult> myPrevDownload;
    uint32_t myPrevW = 0, myPrevH = 0;
    bool myHasPrevTimestamp = false;
    double myPrevTimestampSec = 0.0;
    RawFlowBuffer myLastRawFlow;

    std::atomic<int> myExecCount{0}, mySubmitCount{0}, myAnalyzeCount{0};
    std::atomic<float> myAnalyzeMs{0.0f}, myLastDtSec{0.0f};
};

}   // namespace

// ------------------------------------------------------------------ entry points

extern "C" {

DLLEXPORT void
FillTOPPluginInfo(TOP_PluginInfo* info)
{
    if (!info->setAPIVersion(TOPCPlusPlusAPIVersion))
        return;
    info->executeMode = TOP_ExecuteMode::CPUMem;
    info->customOPInfo.opType->setString("Visionflow");
    info->customOPInfo.opLabel->setString("Vision Flow");
    info->customOPInfo.authorName->setString("SYGNAL Inc.");
    info->customOPInfo.majorVersion = 0;
    info->customOPInfo.minorVersion = 9;
    info->customOPInfo.opIcon->setString("VFL");
    if (info->customOPInfo.opHelpURL) info->customOPInfo.opHelpURL->setString("https://github.com/sygnalinc/Apple-Frameworks-for-TouchDesigner/blob/main/VisionFlow/README.md");
    info->customOPInfo.minInputs = 1;
    info->customOPInfo.maxInputs = 1;
}

DLLEXPORT TOP_CPlusPlusBase*
CreateTOPInstance(const OP_NodeInfo* info, TOP_Context* context)
{
    return new VisionFlowTOP(info, context);
}

DLLEXPORT void
DestroyTOPInstance(TOP_CPlusPlusBase* instance, TOP_Context*)
{
    delete (VisionFlowTOP*)instance;
}

}   // extern "C"
