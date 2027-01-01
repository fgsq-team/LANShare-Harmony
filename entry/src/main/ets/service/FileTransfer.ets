/**
 * 文件传输（v4 协议）—— 平移自
 *   发送：service/version/four/FileSend.java          (send / handleFileTransfer / sendFileStream)
 *   接收：service/version/four/FileServer.java        (handleVersion1 / handleFileTransfer / startReceiveFile)
 *
 * ## 完整的字节序列（已与 Java 源码逐行对齐，未做任何猜测）
 *
 * ### 建链（LANService.makeSocket）
 * ```
 * [4B MAGIC_NUM 0x66677371]        未混淆，服务端靠它做协议分流
 * ```
 *
 * ### 发送方 -> 接收方：请求头
 * ```
 * int      NEW_VERSION_4 = -2
 * string   deviceJson               发送方设备信息（键名见 DeviceCodec.toJson）
 * int      FS_SHARE_FILE = 1101
 * boolean  encData                  文件体是否做了 FileCrypto 变换
 * string   transferJson             {"fromDevice":{...},"type":0,"groupId":0,"files":[...]}
 * ```
 *
 * ### 接收方 -> 发送方：应答
 * ```
 * int      FS_AGREE = 1102  或  FS_NOT_AGREE = 1103
 * ```
 *
 * ### 文件体（按 files 顺序，每个文件一段）
 * ```
 * loop {
 *   int    len                     本次分片字节数，1MB 上限
 *   byte[] data                    若 encData 则已做 ((b-1)&0xFF)^((subTotal+j)&0xFF)
 * }
 * ```
 * ⚠️ **没有结束标记**。接收方按 json 里声明的 length 精确收够就停，
 * 发送方读完文件自然结束。所以 length 字段错一个字节，两边就会错位。
 * 取消时发送方会写一个 `NEW_FS_BREAK = -2`，接收方读到 len <= 0 即中止。
 *
 * ### transferJson 里 files 元素
 * ```json
 * { "fileId":"<uuid>", "name":"a.jpg", "length":12345, "fileType":1, "toUser":"目标名" }
 * ```
 * fileType 取自 MsgFileType（1 图片 / 2 视频 / 5 普通文件 / 6 文件夹），
 * **不是** LCmd 的 3001~3004 —— 详见 core/FileTypes.ets 的说明。
 * 文件夹额外带 `fileCount` 与 `children[]`（每个 child 有 name/length/fileType）。
 *
 * ## 控制流备注
 * 接收方在**收到请求后立刻**回 FS_AGREE（原实现默认 NOT_RECV_DIALOG=true 即自动接收），
 * 不做用户确认弹窗。这与 Android 版默认行为一致。
 */
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { LCmd } from '../core/LCmd';
import { LanConfig } from '../core/LanConfig';
import { Log } from '../core/Logger';
import { JsonNode, JsonParseResult, MiniJson } from '../core/MiniJson';
import { FileCrypto } from '../core/FileCrypto';
import { MsgFileType } from '../core/FileTypes';
import { LanDevice, DeviceCodec } from '../core/DeviceCodec';
import { LanClient } from '../net/LanClient';
import { TcpChannel } from '../net/NativeSocket';
import { ProtoIO } from '../net/ProtoIO';
import { FileSink, FileSource, FileStorage, MagicType, OutgoingFile } from './FileStorage';

const TAG: string = 'FileTransfer';
/** 同步解密之间「让一帧给 UI」的时间预算（ms）。同步循环不放人，UI 全程点不动 */
const UI_YIELD_BUDGET: number = 16;
/** 解密切片大小。整块解会把主线程按住（THREAD_BLOCK_6S） */
const DEC_SLICE: number = 512 * 1024;

/** 分片大小，与 Android 一致（1MB） */
const CHUNK: number = 1024 * 1024;

/** 传输进度 / 结果，直接喂给 UI */
export class TransferReport {
  /** 'send' | 'recv' */
  direction: string = 'send';
  /** 对端设备名 */
  peer: string = '';
  /**
   * ★ 5.3.22：对端 IP —— 群发时用来给每条消息气泡写正确的 peerIp。
   *
   * 【为什么必须自带而不是读全局】单发时 LanService 用 `transferPeerIp` 单例记目标 IP，
   * 传输完成再写进气泡。群发并发时 N 台同时上报，全局字段会被最后一台覆盖，
   * 于是 N 条气泡全挂到同一台设备上（串台）。让每条上报自带 peerIp 就彻底消除竞态。
   * 单发路径也填它，但 LanService 会优先取本字段、为空才回退全局，行为不变。
   */
  peerIp: string = '';
  fileName: string = '';
  /**
   * 5.0.31：这一批的**全部文件名**（顺序 = 传输顺序）。
   * ⚠️ 只在**终态**那一次上报里带（进度上报给它是没意义的重复数据）。
   */
  fileNames: string[] = [];
  fileIndex: number = 1;
  fileCount: number = 1;
  /** 当前文件已传字节 */
  bytes: number = 0;
  /** 当前文件总字节 */
  fileSize: number = 0;
  /** 整批进度 0-100 */
  percent: number = 0;
  /**
   * ★ 5.1.44：这次上报是不是「**分片**」进度。
   *
   * 【为什么需要】分片上报的 `fileIndex/fileCount` 是**片数**
   *   （`part.done` / `total`，片数由对端定、典型 16），而多文件上报的是
   *   「第 i 个 / 共 n 个文件」。**两者数值上无法区分**（都可能相等），
   *   所以只能由上报方显式声明。
   * ⇒ 分片时 UI 不显示 `i/n`（否则被误读成 16 个文件），多文件时显示。
   */
  isSeg: boolean = false;
  done: boolean = false;
  ok: boolean = false;
  message: string = '';
}

export type TransferCallback = (r: TransferReport) => void;

/** 接收方解析出来的一个待收条目 */
class IncomingItem {
  fileId: string = '';
  name: string = '';
  length: number = 0;
  fileType: number = MsgFileType.FILE;
  children: IncomingItem[] = [];
}

export class FileTransfer {
  // ==================================================================
  // 发送
  // ==================================================================

  /**
   * 把一组文件发给对端设备。
   *
   * @param self      本机设备信息（会作为 fromDevice 发给对方）
   * @param target    目标设备（用 devIp / devPort）
   * @param files     待发文件（来自系统文件选择器的 URI）
   * @param encData   是否对文件体做 FileCrypto 变换。需与对端协商一致 ——
   *                  原 Android 端读的是本地偏好 PreConfig.ENC_DATA，
   *                  默认 false，所以鸿蒙侧默认也 false，保证互通。
   * @param onReport  进度回调
   */
  /**
   * 发送文件给指定设备。
   *
   * @param marker 协议代次分隔标记：`LCmd.NEW_VERSION_4`(-2) 或 `LCmd.NEW_VERSION_5`(-3)。
   *   由调用方按 `target.dataVersion >= LCmd.DATA_VERSION_V5` 选。
   *   两者**后续字节完全相同**，marker 只影响两件事：
   *     ① 清单 JSON 里是否带 `resume`（仅 v5 带）；
   *     ② 应答 `1102` 后面是否跟续传偏移 JSON（v5 恒跟，v4 只在显式要续传时跟）。
   */
  static async send(
    self: LanDevice,
    target: LanDevice,
    files: OutgoingFile[],
    encData: boolean,
    marker: number,
    onReport: TransferCallback
  ): Promise<boolean> {
    const client: LanClient = new LanClient();
    const total: number = files.length;
    // ★ 5.3.22：给每条上报注入对端 IP。群发并上报时，LanService 靠它把消息气泡
    //   挂到正确的设备会话，不再依赖会被并发覆盖的全局 transferPeerIp。
    const rep: TransferCallback = (r: TransferReport): void => {
      r.peerIp = target.devIp;
      onReport(r);
    };
    try {
      // ---- 0. 前置校验：大小未知的文件绝对不能发 ----
      // length 是 v4 协议里唯一决定「发多少 / 收多少」的字段。
      // 拿不到真实大小就发，只会换来一个「双方都以为成功」的空文件，
      // 所以这里宁可当场失败并把原因说清楚。
      for (let i = 0; i < files.length; i++) {
        const f: OutgoingFile = files[i];
        if (!f.sizeKnown) {
          FileTransfer.report(rep, 'send', target.devName, f.name, i + 1, total,
            0, 0, 0, true, false,
            `无法读取「${f.name}」的大小，已中止发送（强行发送只会让对方收到 0 字节空文件）`);
          return false;
        }
      }

      const connected: boolean = await client.connect(target.devIp, target.devPort);
      if (!connected) {
        // 把系统错误码原样带出来。只说「连接失败」在真机上等于没说：
        // 2303120 是连不上，201 是权限，401 是参数，排查方向完全不同。
        const why: string = client.error.length > 0 ? `：${client.error}` : '';
        FileTransfer.report(rep, 'send', target.devName, '', 0, total, 0, 0, 0, true, false,
          `无法连接 ${target.devName}（${target.devIp}:${target.devPort}）${why}`);
        return false;
      }
      const chan: TcpChannel | null = client.channel;
      if (chan === null) {
        return false;
      }

      // ---- 1. 建链头：代次标记 + 本机设备 JSON ----
      await chan.send(ProtoIO.join([
        ProtoIO.intBytes(marker),
        ProtoIO.stringBytes(DeviceCodec.toJson(self))
      ]));

      // ---- 2. 文件清单 ----
      // v5 多一个 `resume: 1`：告诉对端「我支持按你的偏移续传，请把偏移表回给我」。
      // 实测：字段类型必须是**整数**，发字符串会让对端直接断连。
      const listJson: string = FileTransfer.buildTransferJson(self, target, files,
        marker === LCmd.NEW_VERSION_5);
      await chan.send(ProtoIO.join([
        ProtoIO.intBytes(LCmd.FS_SHARE_FILE),
        ProtoIO.boolBytes(encData),
        ProtoIO.stringBytes(listJson)
      ]));
      // 这条日志是刻意加的：它把「已经告诉对方要发什么」和「还在等对方点头」
      // 这两个状态分开。少了它，真机上就只能看到「已连接」，无法判断
      // 到底是没发出去、还是发出去了对方不理。
      Log.i(TAG, `已发出文件清单（${files.length} 项 / ${FileTransfer.sumSize(files)} B，`
        + `代次 ${marker === LCmd.NEW_VERSION_5 ? 'v5' : 'v4'}），等待 ${target.devName} 应答 FS_AGREE`);

      // ---- 3. 等应答 ----
      // 15s 内没等到 FS_AGREE 只有两种可能，日志里要说清是哪种，
      // 否则「对端未应答」这四个字在真机上没有任何排查价值：
      //   a) 对端连都没连上我们的请求（对端服务没开 / 被防火墙拦 / 端口不对）
      //   b) 请求到了但被丢弃（对端协议解析失败）
      const resp: number | null = await ProtoIO.readInt(chan, 15000);
      if (resp === null) {
        const stage: string = chan.isClosed
          ? '对端在应答前就断开了连接'
          : '15 秒内没有收到应答';
        FileTransfer.report(rep, 'send', target.devName, '', 0, total, 0, 0, 0, true, false,
          `${stage}（${target.devName} ${target.devIp}:${target.devPort}）`);
        return false;
      }
      if (resp !== LCmd.FS_AGREE) {
        FileTransfer.report(rep, 'send', target.devName, '', 0, total, 0, 0, 0, true, false,
          `对端拒绝接收（应答码 ${resp}）`);
        return false;
      }

      // ---- 3b. 读续传偏移表（v5 / 显式 resume 时才有）----
      // ⚠️ 这一步**不能省也**不能无条件做：
      //   · 该读不读 → 那 4 字节长度前缀会被下一步当成数据片长度，整条流错位；
      //   · 不该读却读 → 卡在 readString 上等一个永远不来的长度，15s 后超时。
      // 判据（实测 12 组得出）：marker===-3 或 我方发了 resume=1 时，对端才带这个 JSON。
      const resumeMap: Map<string, number> | null =
        await FileTransfer.readResumeMap(chan, marker === LCmd.NEW_VERSION_5);
      if (marker === LCmd.NEW_VERSION_5 && resumeMap === null) {
        // 走到这说明流已经不可用（断连/长度异常），继续发只会把数据写丢
        FileTransfer.report(rep, 'send', target.devName, '', 0, total, 0, 0, 0, true, false,
          '对端没有回续传偏移表（连接中断或应答格式异常）');
        return false;
      }

      // ---- 4. 逐个文件传字节 ----
      const grandTotal: number = FileTransfer.sumSize(files);
      let sentBefore: number = 0;
      for (let i = 0; i < files.length; i++) {
        const item: OutgoingFile = files[i];
        // 从对端报来的偏移接着发；没有就从头
        const startAt: number = FileTransfer.offsetOf(resumeMap, item.fileId, item.size);
        const ok: boolean = await FileTransfer.sendOne(chan, item, encData, startAt,
          (sent: number, size: number) => {
            const percent: number = grandTotal > 0
              ? Math.floor((sentBefore + sent) * 100 / grandTotal) : 0;
            FileTransfer.report(rep, 'send', target.devName, item.name, i + 1, total,
              sent, size, percent, false, true, '');
          });
        if (!ok) {
          FileTransfer.report(rep, 'send', target.devName, item.name, i + 1, total,
            0, item.size, 0, true, false, `发送失败：${item.name}`);
          return false;
        }
        sentBefore += item.size > 0 ? item.size : 0;
      }

      // 5.0.31：终态带上整批文件名，UI 才能给「N 个文件」那条记录出缩略图
      const allNames: string[] = [];
      for (let i = 0; i < files.length; i++) {
        allNames.push(files[i].name);
      }
      FileTransfer.report(rep, 'send', target.devName,
        files.length === 1 ? files[0].name : `${files.length} 个文件`,
        total, total, grandTotal, grandTotal, 100, true, true,
        `已发送 ${FileTransfer.human(grandTotal)} 到 ${target.devName}`, allNames);
      return true;
    } catch (e) {
      const err: Error = e as Error;
      Log.e(TAG, `发送异常: ${err.message}`);
      FileTransfer.report(rep, 'send', target.devName, '', 0, total, 0, 0, 0, true, false,
        `发送异常: ${err.message}`);
      return false;
    } finally {
      await client.close();
    }
  }

  /**
   * ★ 5.3.22：一次把同一批文件发给多台在线设备（群发）。
   *
   * 设计忠实移植 Android a6aacf4 的 `SerialPerKeyExecutor` + `fileSendGroup`：
   * - **并发上限 4**：worker 池从共享下标取任务，ArkTS 单线程下靠 `await send`
   *   让出事件循环实现并行；不逐台串行等，否则 N 台要花 N 倍时间。
   * - **每台独立副本、清 fileId**：否则 N 台共用同一个 OutgoingFile 对象，
   *   `buildTransferJson` 里对 `f.fileId` 的回写会互相覆盖；且群发是全新发送，
   *   不该复用单发时的续传 id（会让对端误命中残留 .part）。清掉后由 send 现生成。
   * - **异常一律吞在 worker 里**：任何一台抛错不能让 worker 退出，否则那台
   *   永远停在"待发送"、看起来像卡死（Android 原话：异常吞在 drain 里）。
   * - **上报自带 peerIp**：每台 send 的回调已注入 target.devIp（见 send 的 rep），
   *   LanService 据此把消息气泡挂到正确会话，不串台。
   *
   * @param targets 目标设备列表（调用方已确认在线、且每台按 dataVersion 选好 marker）
   * @param files   待发文件（每台会拿到独立副本，原数组不被修改）
   * @param markerFor 按设备选协议代次的回调（v5 = -3，其余 = -2）
   * @returns 每台的成功标志，顺序与 targets 一致
   */
  static async sendGroup(
    self: LanDevice,
    targets: LanDevice[],
    files: OutgoingFile[],
    encData: boolean,
    markerFor: (t: LanDevice) => number,
    onReport: TransferCallback
  ): Promise<boolean[]> {
    const n: number = targets.length;
    const result: boolean[] = new Array<boolean>(n).fill(false);
    if (n === 0) {
      return result;
    }
    // 并发上限 4，与 Android SerialPerKeyExecutor 一致
    const limit: number = Math.min(4, n);
    let next: number = 0; // 共享下标：单线程下取用是原子的，不需要锁
    const worker = async (): Promise<void> => {
      while (true) {
        const i: number = next;
        next += 1;
        if (i >= n) {
          return;
        }
        const target: LanDevice = targets[i];
        try {
          // 每台一份独立副本 + 清 fileId（群发不复用续传 id）
          const copy: OutgoingFile[] = [];
          for (let k = 0; k < files.length; k++) {
            const src: OutgoingFile = files[k];
            const c: OutgoingFile = new OutgoingFile();
            c.name = src.name;
            c.size = src.size;
            c.sizeKnown = src.sizeKnown;
            c.uri = src.uri;
            c.fileType = src.fileType;
            // fileId 刻意留空 —— send() 的 buildTransferJson 会现生成
            copy.push(c);
          }
          const marker: number = markerFor(target);
          result[i] = await FileTransfer.send(self, target, copy, encData, marker, onReport);
        } catch (e) {
          // ★ 异常吞掉：保证这台有结果、worker 继续取下一条，绝不留在 draining
          const err: Error = e as Error;
          Log.e(TAG, `群发到 ${target.devName} 异常: ${err.message}`);
          result[i] = false;
        }
      }
    };
    const workers: Promise<void>[] = [];
    for (let w = 0; w < limit; w++) {
      workers.push(worker());
    }
    await Promise.all(workers);
    return result;
  }

  /**
   * 发一个文件的字节。对应 FileSend.sendFile + sendFileStream。
   *
   * @param startAt 续传起点（对端已收字节数）。0 = 从头发。
   *   ⚠️ 加密文件的 index 基准必须是**文件内绝对偏移**（`startAt + subTotal`），
   *   不是本次发送的相对字节数 —— 对端解密时用的也是它自己的文件内偏移。
   */
  private static async sendOne(
    chan: TcpChannel,
    item: OutgoingFile,
    encData: boolean,
    startAt: number,
    onChunk: (sent: number, size: number) => void
  ): Promise<boolean> {
    const src: FileSource | null = FileSource.open(item.uri);
    if (src === null) {
      return false;
    }
    const size: number = src.size > 0 ? src.size : item.size;
    item.size = size;
    if (size === 0) {
      // 0 字节文件：对端按 length=0 直接建空文件，不需要发任何分片
      src.close();
      return true;
    }
    // 续传起点收敛到 [0, size]：
    //   · 对端报的偏移比文件还大 ⇒ 说明它手上那份不是同一个文件，作废、从头发；
    //   · 等于 size ⇒ 它其实已经收全了，只等我们收尾，一个分片都不用发。
    let from: number = startAt;
    if (!Number.isFinite(from) || from < 0) {
      from = 0;
    }
    if (from > size) {
      Log.w(TAG, `对端报的续传偏移 ${startAt} 超过文件大小 ${size}，作废从头发`);
      from = 0;
    }
    if (from > 0) {
      if (!src.seek(from)) {
        Log.w(TAG, `续传定位到 ${from} 失败，回退为从头发`);
        from = 0;
      } else {
        Log.i(TAG, `续传 ${item.name}：从第 ${from}/${size} 字节接着发`);
      }
    }
    let subTotal: number = 0;
    let lastPercent: number = 0;
    // 与接收侧同一套口径，实测时两侧速率可以直接对比
    const startedAt: number = Date.now();
    let chunkCount: number = 0;
    // ---- 5.2.15 分段计时探针（纯观测，不改任何逻辑）----
    let segRead: number = 0;
    let segEnc: number = 0;
    let segPack: number = 0;
    let segSend: number = 0;
    let segHook: number = 0;
    let t0: number = 0;
    try {
      // 续传时进度要按「文件全长」算，先补报一次起点，UI 才不会从 0% 跳
      if (from > 0) {
        onChunk(from, size);
      }
      while (from + subTotal < size) {
        const want: number = Math.min(CHUNK, size - from - subTotal);
        t0 = Date.now();
        const chunk: Uint8Array | null = src.readChunk(want);
        segRead += Date.now() - t0;
        if (chunk === null) {
          break;
        }
        const n: number = chunk.length;
        if (encData) {
          // index 必须是「本文件已发送字节数」，与接收端的绝对偏移对齐。
          // ⚠️ 续传时基准要加上 from，否则对端按绝对偏移解密，从第一个分片起就是乱码。
          t0 = Date.now();
          FileCrypto.encData(chunk, n, 0, from + subTotal);
          segEnc += Date.now() - t0;
        }
        // 「4 字节长度 + 数据块」必须**一次**写出去。
        // 分成两次 send 时，那 4 字节会独立成一个 TCP 小包：
        // 即使 Nagle 关了，对端的 delayed ACK 也可能让它先被确认一次再发大块，
        // 等于每 1MB 多付一个 RTT；而且每次 send 都是一次 NAPI 往返 + 一次 Promise 链。
        // 合并后线上字节**完全一样**（接收端照样 readInt 再 readFully），只是少一次 syscall。
        t0 = Date.now();
        const frame: Uint8Array = new Uint8Array(4 + n);
        frame.set(chunk.subarray(0, n), 4);
        FileTransfer.putInt(frame, 0, n);
        segPack += Date.now() - t0;
        t0 = Date.now();
        await chan.send(frame);
        segSend += Date.now() - t0;
        subTotal += n;
        chunkCount += 1;
        // 进度回调节流：1MB 粒度上报，避免 UI 被刷爆。
        // 口径是**文件内绝对进度**（from + subTotal），续传时进度条才不会倒退。
        const doneTotal: number = from + subTotal;
        const percent: number = Math.floor(doneTotal * 100 / size);
        if (percent !== lastPercent || doneTotal >= size) {
          lastPercent = percent;
          t0 = Date.now();
          onChunk(doneTotal, size);
          segHook += Date.now() - t0;
        }
      }
    } catch (e) {
      const err: BusinessError = e as BusinessError;
      Log.e(TAG, `发送文件块失败: ${err.code} ${err.message}`);
      return false;
    } finally {
      src.close();
      FileTransfer.logSeg('V4SEND', item.name, subTotal, chunkCount, startedAt,
        ['读盘', '加密', '拼帧', '发网', '回调'], [segRead, segEnc, segPack, segSend, segHook]);
    }
    if (from + subTotal !== size) {
      Log.w(TAG, `文件 ${item.name} 发送字节数不符: ${from + subTotal} != ${size}`);
      return false;
    }
    Log.i(TAG, `已发送 ${item.name} (${subTotal} B) ${FileTransfer.rateText(subTotal, startedAt, chunkCount)}`);
    return true;
  }

  /**
   * 5.2.15 分段计时（纯探针）：把一次收/发的总耗时拆成若干段 + 「其余」。
   *
   * 【为什么必须留「其余」】HttpRouter 的实测里真凶就是「其余 98.4%」
   * （当时以为是读/写，结果两项加起来 1.6%）。只测自己猜的那几段，
   * 就会再次得出「都不是瓶颈」的错误结论。
   *
   * 「其余」= 总耗时 - 已知各段，包含循环判据、数组分配、Promise 调度等。
   */
  private static logSeg(tag: string, name: string, bytes: number, chunks: number,
    startedAt: number, labels: string[], vals: number[]): void {
    const total: number = Date.now() - startedAt;
    let known: number = 0;
    let parts: string = '';
    for (let i: number = 0; i < labels.length; i++) {
      const v: number = vals[i];
      known += v;
      parts += `${labels[i]}${v}(${FileTransfer.pct(v, total)}%) `;
    }
    const other: number = total > known ? total - known : 0;
    Log.i(TAG, `[${tag}-SEG] ${name} ${bytes}B ${chunks}片 总${total}ms | ${parts}其余${other}(${FileTransfer.pct(other, total)}%)`);
  }

  private static pct(v: number, total: number): number {
    if (total <= 0) {
      return 0;
    }
    return Math.round(v * 1000 / total) / 10;
  }

  /** 往 dst 的 off 处写 4 字节大端 int（避免为此再分配一个小数组） */
  private static putInt(dst: Uint8Array, off: number, v: number): void {
    dst[off] = (v >>> 24) & 0xFF;
    dst[off + 1] = (v >>> 16) & 0xFF;
    dst[off + 2] = (v >>> 8) & 0xFF;
    dst[off + 3] = v & 0xFF;
  }

  /** 构造 v4 的 transferJson。字段与 FileSend.send 完全一致 */
  private static buildTransferJson(self: LanDevice, target: LanDevice, files: OutgoingFile[],
    withResume: boolean): string {
    const items: string[] = [];
    for (let i = 0; i < files.length; i++) {
      const f: OutgoingFile = files[i];
      // ⚠️ 必须用 `f.fileId`（跨连接稳定），不能每次现生成：
      //   对端拿它当 `.lanshare_resume/<fileId>.part` 的文件名，
      //   每次换 id 就等于每次都是「新文件」，续传永远不会命中。
      const fileId: string = f.fileId.length > 0 ? f.fileId : FileTransfer.uuid();
      f.fileId = fileId;
      let extra: string = '';
      // 图片/视频额外字段。Android 接收端会读 video/videoTime/gif，
      // 缺了不致命（getBooleanValue 给 false），但补上更接近原行为。
      if (f.fileType === MsgFileType.IMAGE || f.fileType === MsgFileType.VIDEO) {
        extra = `,"video":${f.fileType === MsgFileType.VIDEO ? 'true' : 'false'},`
          + `"videoTime":${MiniJson.quote('')},"gif":false`;
      }
      items.push('{'
        + `"fileId":${MiniJson.quote(fileId)},`
        + `"name":${MiniJson.quote(f.name)},`
        + `"length":${f.size},`
        + `"fileType":${f.fileType},`
        + `"toUser":${MiniJson.quote(target.devName)}`
        + extra
        + '}');
    }
    const filesJson: string = `[${items.join(',')}]`;
    // `resume` 必须是**整数 1**。实测传字符串 "0" 或 [] / {} 会让 Rust 端直接断连。
    const resume: string = withResume ? ',"resume":1' : '';
    return '{'
      + `"fromDevice":${DeviceCodec.toJson(self)},`
      + '"type":0,"groupId":0,'
      + `"files":${filesJson}`
      + resume
      + '}';
  }

  /**
   * 读对端回的「续传偏移表」。
   *
   * 判据（实测 12 组组合得出，不是推测）：
   *   `marker === -3`（v5）**或** 我方在清单里发了 `resume: 1` 时，
   *   对端在 `int(1102)` 之后会再写一个 `string(json)`，形如 `{"<fileId>": <已收字节>}`。
   *   其余情况**只有 4 字节**，此时多读一次会把后面的数据片长度前缀吃掉。
   *
   * @param expect 是否期望这次一定有偏移表
   * @returns 解析成功的 map；`expect=false` 时返回空 map（表示"没有偏移"）；
   *          期望有但读失败时返回 null。
   */
  private static async readResumeMap(chan: TcpChannel,
    expect: boolean): Promise<Map<string, number> | null> {
    const map: Map<string, number> = new Map<string, number>();
    if (!expect) {
      return map;
    }
    const json: string | null = await ProtoIO.readString(chan, 15000);
    if (json === null) {
      Log.w(TAG, '续传偏移表读取失败（连接中断或长度异常）');
      return null;
    }
    if (json.length === 0) {
      return map;
    }
    const res: JsonParseResult = MiniJson.parse(json);
    if (!res.ok) {
      Log.w(TAG, `续传偏移表不是合法 JSON，按「无偏移」处理：${json.substring(0, 120)}`);
      return map;
    }
    const root: JsonNode = res.root;
    // 顶层是对象：逐个 key 取数字。用 MiniJson 的遍历接口，不自己写解析。
    const keys: string[] = root.keys();
    for (let i = 0; i < keys.length; i++) {
      const k: string = keys[i];
      const node: JsonNode | null = root.field(k);
      if (node === null) {
        continue;
      }
      const v: number = node.asNumber(0);
      if (v > 0) {
        map.set(k, v);
      }
    }
    if (map.size > 0) {
      Log.i(TAG, `对端报来 ${map.size} 个续传偏移`);
    }
    return map;
  }

  /** 查某个文件该从哪个偏移开始发（对端没报 / 报的是 0 就从头） */
  private static offsetOf(map: Map<string, number> | null, fileId: string, size: number): number {
    if (map === null || fileId.length === 0) {
      return 0;
    }
    const v: number | undefined = map.get(fileId);
    if (v === undefined || v <= 0) {
      return 0;
    }
    // 对端报的偏移不可能超过文件本身；超了说明不是同一个文件，按 0 处理
    if (v >= size) {
      return 0;
    }
    return v;
  }

  // ==================================================================
  // 接收
  // ==================================================================

  /**
   * 处理对端发起的一次文件传输请求（v4）。
   *
   * 调用前提：channel 的前 4 字节魔数已被 LanTcpServer 分流时消费，
   * 且调用方已经读走了 NEW_VERSION_4 与对方设备 JSON。
   *
   * @param storage 落盘策略（下载目录 or 沙箱）
   */
  static async receive(
    chan: TcpChannel,
    from: LanDevice,
    storage: FileStorage,
    marker: number,
    onReport: TransferCallback
  ): Promise<boolean> {
    const isV5: boolean = marker === LCmd.NEW_VERSION_5;
    // ★ 5.3.22：与 send 对称，给接收上报也注入对端 IP（单发/群发统一口径）。
    const rep: TransferCallback = (r: TransferReport): void => {
      r.peerIp = from.devIp;
      onReport(r);
    };
    try {
      // ---- 1. 读请求头 ----
      const encDataRaw: boolean | null = await ProtoIO.readBoolean(chan, 15000);
      if (encDataRaw === null) {
        return false;
      }
      const encData: boolean = encDataRaw;
      const json: string | null = await ProtoIO.readString(chan, 15000);
      if (json === null) {
        return false;
      }
      const items: IncomingItem[] = FileTransfer.parseTransferJson(json);
      if (items.length === 0) {
        Log.w(TAG, '文件清单为空或解析失败，拒绝');
        // ⚠️ 拒绝也要用**同一形态**的应答：v5 的对端在等 `int + string`，
        //   只回 4 字节 int 会让它把后面数据片长度当成偏移表长度去读。
        await FileTransfer.sendAck(chan, false, isV5, '{}');
        return false;
      }
      // 清单里的 `resume` 决定这次要不要带偏移表（v5 恒带；v4 只在对方显式要时带）
      const wantResume: boolean = isV5 || FileTransfer.wantsResume(json);

      // ---- 2. 算续传偏移表，再一次性应答 ----
      // 必须「先算后发」：偏移表要跟着 1102 一起出去，分两次发等于多一个包，
      // 而且对端是「读到 1102 就接着读字符串」，晚一毫秒都会让它先读超时。
      let offsets: string = '{}';
      let resumeDir: string = '';
      if (wantResume) {
        resumeDir = storage.resumeDir();
        offsets = FileTransfer.buildOffsetJson(items, storage, resumeDir);
      }
      await FileTransfer.sendAck(chan, true, wantResume, offsets);
      const names: string[] = [];
      for (let i = 0; i < items.length; i++) {
        names.push(items[i].name);
      }
      Log.i(TAG, `接收来自 ${from.devName} 的 ${items.length} 项（${isV5 ? 'v5' : 'v4'}`
        + `${wantResume ? '，偏移表 ' + offsets : ''}）: ${names.join(', ')}`);

      // ---- 3. 逐项接收 ----
      const total: number = items.length;
      let grand: number = 0;
      for (let i = 0; i < total; i++) {
        grand += items[i].length;
      }
      let done: number = 0;
      for (let i = 0; i < total; i++) {
        const item: IncomingItem = items[i];
        const ok: boolean = await FileTransfer.receiveOne(chan, item, encData, storage,
          wantResume ? resumeDir : '', i + 1, total,
          (got: number, size: number) => {
            const percent: number = grand > 0 ? Math.floor((done + got) * 100 / grand) : 0;
            FileTransfer.report(rep, 'recv', from.devName, item.name, i + 1, total,
              got, size, percent, false, true, '');
          });
        if (!ok) {
          FileTransfer.report(rep, 'recv', from.devName, item.name, i + 1, total,
            0, item.length, 0, true, false, `接收失败：${item.name}`);
          return false;
        }
        done += item.length;
      }

      // ★★★ 5.1.56：`names` 是**收文件之前** push 的副本（见上方 :395），
      //   `item.name` 被改名回写不会更新它 ⇒ 文件页列表仍显示旧名。
      //   收完后的权威文件名以 `item.name` 为准，`names` 必须跟着刷新（改名回写见下方）。
      for (let i: number = 0; i < items.length; i++) {
        names[i] = items[i].name;
      }
      FileTransfer.report(rep, 'recv', from.devName,
        total === 1 ? items[0].name : `${total} 个文件`,
        total, total, grand, grand, 100, true, true,
        `已接收 ${total} 项，保存到 ${storage.describe}`, names);
      return true;
    } catch (e) {
      const err: Error = e as Error;
      Log.e(TAG, `接收异常: ${err.message}`);
      FileTransfer.report(rep, 'recv', from.devName, '', 0, 1, 0, 0, 0, true, false,
        `接收异常: ${err.message}`);
      return false;
    }
  }

  /**
   * 发应答。
   *
   * 形态只有两种，**必须与对端期望逐字节一致**：
   *   · `withOffsets=false`：`int(1102/1103)`                      —— 4 字节
   *   · `withOffsets=true` ：`int(1102/1103) + string(偏移表JSON)`  —— 4 + 4 + N
   *
   * 实测：v5 对端在 `-3` 下**永远**按「int + string」读，
   * 所以给它发 4 字节会让它把后续数据片的长度前缀当成字符串长度，整条流错位。
   */
  private static async sendAck(chan: TcpChannel, agree: boolean, withOffsets: boolean,
    offsetsJson: string): Promise<void> {
    const code: number = agree ? LCmd.FS_AGREE : LCmd.FS_NOT_AGREE;
    if (withOffsets) {
      await chan.send(ProtoIO.join([
        ProtoIO.intBytes(code),
        ProtoIO.stringBytes(offsetsJson)
      ]));
      return;
    }
    await chan.send(ProtoIO.intBytes(code));
  }

  /**
   * 清单里有没有 `resume: 1`（v4 对端显式要续传时也会带）。
   * 解析失败一律当「不要」—— 宁可少发一次偏移表，也不要多发一个包把流搞错位。
   */
  private static wantsResume(listJson: string): boolean {
    const res: JsonParseResult = MiniJson.parse(listJson);
    if (!res.ok) {
      return false;
    }
    const node: JsonNode | null = res.root.field('resume');
    if (node === null) {
      return false;
    }
    return node.asNumber(0) === 1;
  }

  /**
   * 构造续传偏移表：`{"<fileId>": <已落盘字节数>}`，只列**确实有残片**的条目。
   *
   * ★ 5.3.17：现在**递归处理文件夹子项**。
   *   实测（Rust）与源码（Android V5）都按 **child.fileId** 做续传键，
   *   偏移表里放的是 child 的 id，不是顶层 folder 的 id。
   *   · 顶层普通文件：直接查 `<fileId>.part`
   *   · 文件夹：遍历 children，每个 child 查 `<child.fileId>.part`；
   *     已经完整落盘的 child 也报它的 length（让对端跳过），并清理过期残片。
   */
  private static buildOffsetJson(items: IncomingItem[], storage: FileStorage,
    resumeDir: string): string {
    const parts: string[] = [];
    for (let i = 0; i < items.length; i++) {
      const it: IncomingItem = items[i];
      if (it.fileType === MsgFileType.FOLDER) {
        // 文件夹本身不作为 key（两端都不认 folder id），只处理它的子项
        for (let j = 0; j < it.children.length; j++) {
          const child: IncomingItem = it.children[j];
          if (child.fileId.length === 0 || child.length <= 0) {
            continue;
          }
          const have: number = storage.resumeOffset(resumeDir, child.fileId);
          // 与顶层文件同口径：残片已收满/超长就丢弃且不报（让对端从头发这个 child）。
          // 这里不报 child.length，避免依赖对端 offsetOf 对 v>=size 的语义。
          if (have <= 0 || have >= child.length) {
            if (have >= child.length && child.length > 0) {
              storage.dropResume(resumeDir, child.fileId);
            }
            continue;
          }
          parts.push(`${MiniJson.quote(child.fileId)}:${have}`);
        }
        continue;
      }
      if (it.fileId.length === 0) {
        continue;
      }
      const have: number = storage.resumeOffset(resumeDir, it.fileId);
      // 已收满或超过声明长度的残片不能用：那是上一次传输残留的坏数据。
      // ⚠️ 这里保持原有行为（丢弃且不报，让对端从头发），
      //    不改成"报 length 让对端跳过" —— 因为我们的 offsetOf 对 v>=size
      //    是按 0 处理的，两边必须一致，否则会把两个改动耦合在一起。
      if (have <= 0 || have >= it.length) {
        if (have >= it.length && it.length > 0) {
          storage.dropResume(resumeDir, it.fileId);
        }
        continue;
      }
      parts.push(`${MiniJson.quote(it.fileId)}:${have}`);
    }
    return parts.length === 0 ? '{}' : `{${parts.join(',')}}`;
  }

  /** 收一个条目（文件或文件夹） */
  private static async receiveOne(
    chan: TcpChannel,
    item: IncomingItem,
    encData: boolean,
    storage: FileStorage,
    resumeDir: string,
    index: number,
    count: number,
    onChunk: (got: number, size: number) => void
  ): Promise<boolean> {
    void index;
    void count;
    const dir: string = storage.categoryDir(item.name);

    if (item.fileType === MsgFileType.FOLDER) {
      const folderPath: string = storage.uniquePath(dir, item.name);
      FileStorage.mkdirs(folderPath);
      let acc: number = 0;
      for (let i = 0; i < item.children.length; i++) {
        const child: IncomingItem = item.children[i];
        // ★ 5.3.17：child 也走续传。
        //   `receiveStreamTo` 只要拿到非空 resumeDir + child.fileId，
        //   就会把字节写进 `<resumeDir>/<child.fileId>.part`，收满后改名到 folderPath。
        //   这样文件夹传到一半断了，下次能从 child 的残片续起（与 Rust/Android 一致）。
        const ok: boolean = await FileTransfer.receiveStreamTo(
          chan, child, encData, folderPath, resumeDir,
          (got: number, _size: number) => {
            onChunk(acc + got, item.length);
          });
        if (!ok) {
          return false;
        }
        acc += child.length;
      }
      return true;
    }

    return await FileTransfer.receiveStreamTo(chan, item, encData, dir, resumeDir,
      (got: number, size: number) => {
        onChunk(got, size);
      });
  }

  /**
   * 把一个文件的字节流落到磁盘。
   *
   * @param resumeDir 非空表示走续传：先写 `<resumeDir>/<fileId>.part`，
   *   收满后再改名到正式位置。空串 = 普通一次性接收。
   */
  private static async receiveStreamTo(
    chan: TcpChannel,
    item: IncomingItem,
    encData: boolean,
    dir: string,
    resumeDir: string,
    onChunk: (got: number, size: number) => void
  ): Promise<boolean> {
    // ★ 5.1.51：改成 let —— 收完可能按魔数改名
    let path: string = FileStorage.uniquePathIn(dir, item.name);

    if (item.length <= 0) {
      // 0 字节条目（空文件）只需建文件，没有任何分片
      return FileSink.createEmpty(path);
    }

    // ---- 续传：先在 .part 上接着写 ----
    const useResume: boolean = resumeDir.length > 0 && item.fileId.length > 0;
    let partPath: string = '';
    let sink: FileSink | null = null;
    if (useResume) {
      partPath = `${resumeDir}/${FileStorage.sanitize(item.fileId)}.part`;
      sink = FileSink.appendAt(partPath);
    } else {
      sink = FileSink.create(path);
    }
    if (sink === null) {
      return false;
    }
    // 续传起点 = 残片当前长度。发送端会从对端报的这个偏移接着发，
    // 两边必须用同一个数，否则写位置与数据错开。
    let subTotal: number = useResume ? sink.bytesWritten : 0;
    if (subTotal > 0) {
      Log.i(TAG, `续传接收 ${item.name}：残片已有 ${subTotal}/${item.length} B`);
      onChunk(subTotal, item.length);
    }
    // 收完要打一行速率：真机上「接收比发送慢」这类问题，
    // 没有这一行就只能靠猜（是网络慢、写盘慢、还是事件循环被空转吃掉了）。
    const startedAt: number = Date.now();
    let chunkCount: number = 0;
    let lastPercent: number = 0;
    let lastYieldAt: number = Date.now();
    // ---- 5.2.15 分段计时探针（纯观测，不改任何逻辑）----
    //   理由见 docs/patch_scripts/patch_5215_segprobe.py 头注释：
    //   「V4 慢在哪」此前全是推理且连错五轮，这里只做分段计时，不做任何猜测性优化。
    let segRead: number = 0;
    let segDec: number = 0;
    let segWrite: number = 0;
    let segYield: number = 0;
    let segHook: number = 0;
    let t0: number = 0;
    try {
      while (subTotal < item.length) {
        t0 = Date.now();
        const len: number | null = await ProtoIO.readInt(chan, 60000);
        if (len === null) {
          return false;
        }
        if (len <= 0) {
          // 发送方主动中止（NEW_FS_BREAK = -2）或流已错位
          Log.w(TAG, `接收中止，len=${len}（已收 ${subTotal}/${item.length}）`);
          return false;
        }
        if (len > 8 * 1024 * 1024) {
          Log.e(TAG, `分片长度异常: ${len}`);
          return false;
        }
        const chunk: Uint8Array | null = await chan.readExactly(len, 60000);
        segRead += Date.now() - t0;
        if (chunk === null) {
          return false;
        }
        if (encData) {
          // index 必须是「本文件已接收字节数」，与发送端的 subTotal 对齐。
          // 切片 + 让帧的理由：逐字节 JS 循环是同步的，
          // 整块解密会把 UI 线程按住，接收期间切 Tab 会卡好几秒。
          let off: number = 0;
          while (off < len) {
            const slice: number = Math.min(DEC_SLICE, len - off);
            t0 = Date.now();
            FileCrypto.decData(chunk, slice, off, subTotal + off);
            segDec += Date.now() - t0;
            off += slice;
            if (Date.now() - lastYieldAt >= UI_YIELD_BUDGET) {
              lastYieldAt = Date.now();
              t0 = Date.now();
              await FileTransfer.yieldFrame();
              segYield += Date.now() - t0;
            }
          }
        }
        t0 = Date.now();
        const wrote: boolean = sink.append(chunk);
        segWrite += Date.now() - t0;
        if (!wrote) {
          return false;
        }
        chunkCount += 1;
        subTotal += len;
        const percent: number = Math.floor(subTotal * 100 / item.length);
        if (percent !== lastPercent || subTotal >= item.length) {
          lastPercent = percent;
          t0 = Date.now();
          onChunk(subTotal, item.length);
          segHook += Date.now() - t0;
        }
        if (Date.now() - lastYieldAt >= UI_YIELD_BUDGET) {
          lastYieldAt = Date.now();
          t0 = Date.now();
          await FileTransfer.yieldFrame();
          segYield += Date.now() - t0;
        }
      }
    } finally {
      sink.close();
      FileTransfer.logSeg('V4RECV', item.name, subTotal, chunkCount, startedAt,
        ['读', '解', '写', '让帧', '回调'], [segRead, segDec, segWrite, segYield, segHook]);
    }
    // ---- 续传收尾：残片凑齐了才改名成正式文件 ----
    // ⚠️ 字节数不够时**不能**改名，也不能删残片 —— 残片正是下一次续传的起点。
    //   只有「收满了」和「确定这份残片已经废了」两种情况下才动它。
    if (useResume) {
      if (subTotal !== item.length) {
        Log.w(TAG, `续传接收未完成 ${item.name}：${subTotal}/${item.length}，保留残片待续`);
        return false;
      }
      try {
        fileIo.renameSync(partPath, path);
      } catch (e) {
        const err: BusinessError = e as BusinessError;
        Log.e(TAG, `续传残片改名失败 ${partPath} → ${path}: ${err.code} ${err.message}`);
        return false;
      }
      Log.i(TAG, `续传完成，残片已转正：${partPath} → ${path}`);
    }
    // ★★ 5.1.51：收完按魔数纠正后缀并回写 path
    // ★★★ 5.1.56：**必须回写 `item.name`**。
    //   `receiveOne` 上层（`receive` 的 report、以及收完汇总的 `names[]`）
    //   全部取自 `item.name`（协议原始名）⇒ 只改 `path` 等于改了个没人读的变量，
    //   磁盘上改了名、UI 与相册判定仍用旧名 ⇒ 「看起来完全没生效」。
    //   （5.1.55 踩过同一个坑，当时只修了一条路径。）
    const before: string = path;
    path = MagicType.fixExtByMagic(path);
    if (path !== before) {
      item.name = MagicType.baseNameOf(path);
      Log.i(TAG, `v4 改名回写：${before} → ${path}（item.name = ${item.name}）`);
    }
    if (subTotal !== item.length) {
      Log.w(TAG, `接收字节数不符: ${subTotal} != ${item.length}`);
      return false;
    }
    Log.i(TAG, `已保存 ${path} (${subTotal} B) ${FileTransfer.rateText(subTotal, startedAt, chunkCount)}`);
    return true;
  }

  /** 让出一帧给 UI 线程（setTimeout 0）：同步循环里定期放人，UI 才点得动 */
  private static yieldFrame(): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, 0);
    });
  }

  /**
   * 「字节数 + 耗时 + 平均速率 + 分片数」一行。
   * 收发两侧都用它，实测时可以直接对比同一台机器做发送方和做接收方的差异。
   */
  private static rateText(bytes: number, startedAt: number, chunks: number): string {
    const ms: number = Date.now() - startedAt;
    if (ms <= 0) {
      return `${chunks} 片`;
    }
    const mbps: number = (bytes / 1048576) / (ms / 1000);
    return `${chunks} 片 / ${ms}ms / ${mbps.toFixed(1)} MB/s`;
  }

  /** 解析 transferJson 的 files 数组 */
  private static parseTransferJson(json: string): IncomingItem[] {
    const out: IncomingItem[] = [];
    const res: JsonParseResult = MiniJson.parse(json);
    if (!res.ok) {
      Log.w(TAG, `transferJson 解析失败: ${res.error}`);
      return out;
    }
    const filesNode: JsonNode | null = res.root.field('files');
    if (filesNode === null || !filesNode.isArray()) {
      return out;
    }
    for (let i = 0; i < filesNode.count; i++) {
      const f: JsonNode | null = filesNode.at(i);
      if (f === null) {
        continue;
      }
      const item: IncomingItem = new IncomingItem();
      item.fileId = FileTransfer.str(f, 'fileId');
      item.name = FileTransfer.str(f, 'name');
      if (item.name.length === 0) {
        item.name = `unnamed_${i}`;
      }
      item.length = FileTransfer.num(f, 'length');
      item.fileType = FileTransfer.num(f, 'fileType', MsgFileType.FILE);
      const children: JsonNode | null = f.field('children');
      if (children !== null && children.isArray()) {
        for (let j = 0; j < children.count; j++) {
          const c: JsonNode | null = children.at(j);
          if (c === null) {
            continue;
          }
          const child: IncomingItem = new IncomingItem();
          // ★ 5.3.17：child 的 fileId 必须读。
          //   Rust 与 Android 的 V5 都按 **child.fileId** 做续传键：
          //   实测 Rust 重发文件夹时回的偏移表是 {"<child.fileId>":<已收字节>}，
          //   顶层 folder id 不在表里。读不到它就无法命中子文件残片。
          child.fileId = FileTransfer.str(c, 'fileId');
          child.name = FileTransfer.str(c, 'name');
          child.length = FileTransfer.num(c, 'length');
          child.fileType = FileTransfer.num(c, 'fileType', MsgFileType.FILE);
          if (child.name.length > 0) {
            item.children.push(child);
          }
        }
      }
      out.push(item);
    }
    return out;
  }

  private static str(n: JsonNode, key: string): string {
    const v: JsonNode | null = n.field(key);
    return v === null ? '' : v.asString('');
  }

  private static num(n: JsonNode, key: string, def: number = 0): number {
    const v: JsonNode | null = n.field(key);
    return v === null ? def : Math.floor(v.asNumber(def));
  }

  // ==================================================================
  // 工具
  // ==================================================================

  private static sumSize(files: OutgoingFile[]): number {
    let total: number = 0;
    for (let i = 0; i < files.length; i++) {
      total += files[i].size;
    }
    return total;
  }

  /** 不引入 crypto 依赖，用时间戳 + 随机数拼一个够用的 uuid */
  static uuid(): string {
    const rnd: number = Math.floor(Math.random() * 4294967296);
    return `${Date.now().toString(16)}-${rnd.toString(16).padStart(8, '0')}`;
  }

  static human(bytes: number): string {
    if (bytes < 1024) {
      return `${bytes} B`;
    }
    if (bytes < 1024 * 1024) {
      return `${(bytes / 1024).toFixed(1)} KB`;
    }
    if (bytes < 1024 * 1024 * 1024) {
      return `${(bytes / 1048576).toFixed(1)} MB`;
    }
    return `${(bytes / 1073741824).toFixed(2)} GB`;
  }

  private static report(
    cb: TransferCallback,
    direction: string,
    peer: string,
    fileName: string,
    fileIndex: number,
    fileCount: number,
    bytes: number,
    fileSize: number,
    percent: number,
    done: boolean,
    ok: boolean,
    message: string,
    names: string[] = [],
    peerIp: string = ''
  ): void {
    const r: TransferReport = new TransferReport();
    r.direction = direction;
    r.peer = peer;
    r.peerIp = peerIp;
    r.fileName = fileName;
    r.fileIndex = fileIndex;
    r.fileCount = fileCount;
    r.bytes = bytes;
    r.fileSize = fileSize;
    r.percent = percent;
    r.done = done;
    r.ok = ok;
    r.message = message;
    r.fileNames = names;
    try {
      cb(r);
    } catch (e) {
      Log.w(TAG, '进度回调异常');
    }
  }
}

/** 供 LanConfig 之外的地方引用，避免外部直接依赖 LanConfig */
export const DEFAULT_TRANSFER_PORT: number = LanConfig.DEFAULT_FILE_SERVER_PORT;
