# virtio-blk 上 ext4 journal recovery 变慢问题报告

- 日期：2027-01-01（问题观测于 2026-12-30，RK3588 sysoul_x3300 板）
- 环境：hvisor + zone0 Linux + zone1 Linux（NPU）+ zone2 Android（RK3588 sysoul_x3300，eMMC）
- 目的：说明 `zone1 /data`（`zone1_data`，ext4 on virtio-blk）在冷启动时 `mount` 耗时 ~51 秒的原因，并给出在 QEMU 中复现与定位的步骤

---

## 1. TL;DR

- 不是文件系统损坏，也不是配置错误：`zone1_data`（16 GiB ext4）在多次非正常关机后带着 `needs_recovery`（jbd2 journal 有待回放事务），zone1 的 initramfs 执行 `mount /dev/vdb /data` 时先做 **ext4 journal recovery**。
- 这个 recovery 本身是正常行为，但它经过了 **hvisor-tool 的 virtio-blk 后端**：每个块 I/O 都要走
  guest → hvisor EL2 trap → 共享 req ring → IPI/eventfd → zone0 用户态 hvisor-tool → 线程唤醒 → pread/pwrite eMMC → ioctl 返回 → vgic 注入虚拟中断 → guest。
  单次 I/O 往返延迟远高于普通 virtio（/本地磁盘），journal recovery 成百上千次同步元数据 I/O 累加后达到 **~51 秒**，zone1 看起来“卡死在挂载 /data”。
- 对照证据：同一时刻 `zone0_data`（`mmcblk0p8`，同样带 `needs_recovery`）因为走 **本地 eMMC**，recovery 只花 ~0.1 s；zone1 的只读 rootfs（`vda`）不置 `needs_recovery`，挂载也是瞬间完成。
- 在未挂载状态下对 `mmcblk0p10` 跑 `e2fsck -fy` 清掉了 `needs_recovery`、orphan inode 和计数不一致；之后 zone1 启动时 `vdb` 挂载不再需要回放 journal，50 秒的“卡顿”消失。
- **核心假设（待 QEMU 确认）**：问题不是 ext4 journal 本身，而是 **hvisor-tool virtio-blk 后端的 per-I/O 延迟过高**（多跳陷入/唤醒/中断注入），在 jbd2 这种“大量小同步元数据 I/O + barrier/flush”的负载下被放大。
- 注意与另一个独立问题区分：zone1 的偶发“早期挂死”（`crypto_algapi_init → kick_all_cpus_sync` 的 RCU stall，卡在 `smp_call_function_many_cond` 等其它 vCPU 的 IPI/SGI）是 hvisor vgic/SGI 的问题，和 ext4 recovery 无关。

---

## 2. 复现环境与配置

### 2.1 硬件/系统

| 项 | 值 |
|---|---|
| 板卡 | RK3588 sysoul_x3300，eMMC |
| 内核（zone0/zone1 共用同一 Image） | Linux **6.1.118**（`linux61_sdk` kernel-6.1，`sysoul_x3300_defconfig`，`#2 SMP`） |
| Hypervisor | hvisor（`luanlai/haier` @ `e92d73ae`） + hvisor-tool（monorepo 内） |
| zone0 | Debian 12 rootfs（`zone0_rootfs` 只读）+ `zone0_data`（ext4，overlay upper） |
| zone1 | Debian 12 rootfs（`zone1_rootfs` 只读，`/dev/vda`）+ `zone1_data`（ext4 16 GiB，`/dev/vdb`，`/data`，overlay upper） |
| 磁盘 | eMMC；zone1 的两块盘都是 **virtio-blk**（后端是 zone0 的 hvisor-tool，raw 分区） |

### 2.2 zone1 的磁盘与挂载流程

- zone1 的内核/DTB/initramfs 由 hvisor-tool 从 zone0 的 `/opt/hvisor/` 加载，`zone1-linux-npu.json`：

  ```json
  "kernel_filepath": "./zone1-linux-Image",
  "dtb_filepath": "./sysoul_x3300_zone1-linux-npu.dtb",
  "kernel_load_paddr": "0x30400000",
  "dtb_load_paddr": "0x30000000",
  "modules": [ { "name": "ramdisk", "filepath": "./zone1-initramfs.cpio.gz", "load_paddr": "0x34000000" } ]
  ```
- zone1 DTB `/chosen`：`bootargs = "console=hvc0 root=/dev/vda rootwait ro"`，initrd 窗口 `0x34000000–0x341a774b`（= zone1-initramfs.cpio.gz 大小 1,734,475 B）。
- zone1 的 initramfs init（`program/initramfs/zone1/init`）：

  ```sh
  /bin/busybox mount -o ro /dev/vda /lower        # zone1_rootfs (12 GiB ext4)
  /bin/busybox mount /dev/vdb /data               # zone1_data (16 GiB ext4, rw)  ← 慢在这里
  /bin/busybox mkdir -p /data/overlay/upper /data/overlay/work
  /bin/busybox mount -t overlay overlay -o lowerdir=/lower,upperdir=/data/overlay/upper,workdir=/data/overlay/work /newroot
  exec /bin/busybox switch_root /newroot /sbin/init
  ```
- zone1 的两块 virtio-blk 在 `zones-npu-android.json` 中：

  | 设备 | 地址 | irq | 后端 img |
  |---|---|---|---|
  | blk #1 | `0xff9d0000` | `0x41` | `/dev/disk/by-partlabel/zone1_rootfs`（vda） |
  | blk #2 | `0xffa20000` | `0x6c` | `/dev/disk/by-partlabel/zone1_data`（vdb） |
  | console | `0xff9e0000` | `0x42` | — |
  | scmi | `0xff9c0000` | `0x44` | — |
  | net | `0xffa00000` | `0x45` | tap0 |

- `zone1_data.img` 由 `program/build/make-disk-images.sh` 创建：`truncate -s 16G` + `mkfs.ext4 -q -F -L zone1_data -m 0`（默认 mke2fs 参数，未改 journal 大小）。`zone1_data` 分区在 eMMC 上是 `mmcblk0p10`。

### 2.3 hvisor-tool virtio-blk 后端路径（`hvisor-tool/linux/daemon/virtio/`）

一次 zone1 的 virtio-blk I/O 大致经过：

1. guest 写 MMIO 寄存器（QueueNotify 0x50，或读 InterruptStatus 0x60 等）→ 触发 stage-2 陷入 hvisor EL2；
2. hvisor `mmio_virtio_handler`（`src/device/virtio_trampoline.rs`）把 `HvisorDeviceReq` 压入共享 1 页 `virtio_bridge` 的 `req_list`（`MAX_REQ=32`），并通过 IPI（`IRQ_WAKEUP_VIRTIO_DEVICE`）通知 root zone；
   - **config 空间读/写**（`need_interrupt==0`，如读 InterruptStatus）：hvisor 在 EL2 **忙等** `cfg_flags[cpu]` 更新，`MAX_WAIT_TIMES=100_000_000` 次后打印 `virtio backend is too slow, please check it! addr: ... is_write: ...`；
   - **QueueNotify**（`need_interrupt==1`）：压入请求后立即返回 guest；
3. zone0 的 `hvisor.ko` IRQ handler → `eventfd_signal()` 唤醒用户态 `hvisor-tool` 主循环（`handle_virtio_requests()`，`epoll_wait` + `consume_pending_requests()`）；
4. `virtio_handle_req()` → `virtio_mmio_write(QUEUE_NOTIFY)` → `virtio_blk_notify_handler()` → `pthread_cond_broadcast()` 唤醒该 blk 设备专属的 `blkproc_thread`；
5. `blkproc_thread` 处理 virtqueue（`virtq_blk_handle_one_request`：对 img 文件的 `pread`/`pwrite`/`fsync`）→ `virtio_inject_irq()` → `ioctl(ko_fd, HVISOR_FINISH_REQ)`；
6. hvisor 读 `res_list`，向 guest 注入虚拟中断（vgic），guest 的 virtio-blk 驱动收中断完成请求。

也就是说，**每个 I/O 都是一条跨 guest/hypervisor/内核模块/用户态 epoll/condvar/系统调用/中断注入的长链**；请求之间若有时序依赖（jbd2 的元数据写入 + flush/barrier 提交），无法靠 virtqueue 批量合并掩盖延迟。

---

## 3. 现象与实测数据

### 3.1 zone1 启动时间线（带 `needs_recovery` 的那次启动）

zone1 的 console 日志（`/var/log/hvisor/zone1-console.log`，由 zone0 的 `cat /dev/pts/0` 采集）：

```text
[   29.151455] Run /init as init process
[   29.161101] EXT4-fs (vda): mounting with "discard" option, but the device does not support discard
[   29.162116] EXT4-fs (vda): mounted filesystem with ordered data mode. Quota mode: disabled.
[   80.675669] EXT4-fs (vdb): recovery complete
[   80.678741] EXT4-fs (vdb): mounting with "discard" option, but the device does not support discard
[   80.678987] EXT4-fs (vdb): mounted filesystem with ordered data mode. Quota mode: disabled.
[   81.453957] systemd-journald[186]: Collecting audit messages is disabled.
```

- `vda`（只读 rootfs）挂载：~1 ms；
- **`vdb`（rw data）挂载：29.16s → 80.68s，约 51.5 秒**，其中 `EXT4-fs (vdb): recovery complete` 是 jbd2 journal recovery 结束的时刻；
- 作为参照：zone0（根文件系统/数据都在本地 eMMC）从内核启动到 `Run /init` 约 **9.4s**，而 zone1 到 `Run /init` 约 **29.1s**（zone1 的内核初始化同样因为 virtio 配置访问/SCSI-SCMI 等跨 hypervisor 往返而明显更慢）。

### 3.2 `needs_recovery` 与 e2fsck

启动前从 zone0 侧看分区状态：

```text
# dumpe2fs -h /dev/mmcblk0p10
Filesystem features: has_journal ext_attr resize_inode dir_index filetype needs_recovery extent
                    64bit flex_bg sparse_super large_file huge_file dir_nlink extra_isize metadata_csum
Filesystem state:  clean
Mount count:       2
Last checked:      Tue Dec 29 00:40:41 2026

# fsck.ext4 -n /dev/mmcblk0p10
Warning: skipping journal recovery because doing a read-only filesystem check.
zone1_data: clean, 1321/1048576 files, 145744/4194304 blocks
```

- `needs_recovery` 在 features 里，说明有 journal 需要回放；`Filesystem state: clean` 只表示 `s_state` 无错误记录，**不代表一致**。
- `fsck.ext4 -n` 只读检查会跳过 journal recovery，所以它只是“看起来 clean”的预览。
- 同一时间 `zone0_data`（`mmcblk0p8`）也有 `needs_recovery`，但 zone0 启动时 `EXT4-fs (mmcblk0p8): recovery complete` 在 **9.688 s** 就结束（内核 9.688s 挂载完成，耗时 ~0.1 s）——因为走本地 eMMC。
- zone0_rootfs（p7）/zone1_rootfs（p9）是只读挂载，features 里没有 `needs_recovery`。

在 `hvisor zone shutdown -id 1`（确保 zone1 不再挂载 vdb）后执行：

```text
# e2fsck -fy /dev/mmcblk0p10
Clearing orphaned inode 655538 (uid=0, gid=0, mode=0100600, size=0)
Pass 1: Checking inodes, blocks, and sizes
Pass 2: Checking directory structure
Pass 3: Checking directory connectivity
Pass 4: Checking reference counts
Pass 5: Checking group summary information
Free blocks count wrong (4048560, counted=4046473).
Fix? yes
Free inodes count wrong (1047256, counted=1047255).
Fix? yes
zone1_data: ***** FILE SYSTEM WAS MODIFIED *****
zone1_data: 1321/1048576 files (0.4% non-contiguous), 147831/4194304 blocks
```

之后 `dumpe2fs -h /dev/mmcblk0p10` 的 features 中 `needs_recovery` 消失、state clean。随后一次成功启动（先经历了一次与 ext4 无关的 RCU stall 启动，见第 6 节）中，zone1 在约 1 分钟内就到登录提示、DHCP 正常、`rkllm-web active`；没有再观察到 51s 级别的 vdb 挂载停顿。

### 3.3 为什么文件系统会脏

调试/测试期间多次非正常断电/硬复位：

- `echo b > /proc/sysrq-trigger`（sysrq 硬重启，不走 sync/umount）；
- `hvisor zone shutdown -id 1`（直接杀 zone，zone1 来不及 `sync`/umount）；
- `reboot` 时踩到 zone0 内核的 `optee_shutdown → tee_shm_put` Oops/panic 再硬复位。

zone1 的 `/data` 是 overlay upper，systemd/journald 持续有写入；被硬杀时正好处于事务中间，于是 `needs_recovery` 一直处于置位、journal 里积累未 checkpoint 的事务，每次启动都要回放。

### 3.4 观察到的相关日志

- 现场串口日志中曾出现 hvisor 的告警：

  ```text
  virtio backend is too slow, please check it! addr: ff9d0060 is_write: false
  ```

  `0xff9d0000` = zone1 的 blk #1（`zone1_rootfs`），`base+0x60` = virtio-mmio `InterruptStatus` 寄存器；这是 **config 空间同步读**在 hvisor EL2 里等 hvisor-tool 回写 `cfg_flags` 超过 `MAX_WAIT_TIMES` 的告警，说明 config 请求的往返/后端响应本来就慢（对应地 blk #2 `zone1_data` 的 InterruptStatus 地址是 `0xffa20060`）。
- 这些 `too slow` 告警不是致死性的（只是慢）；真正导致“看不到 `Run /init`”的是另一个问题（见第 6 节）。

---

## 4. 根因分析

### 4.1 直接原因

`zone1_data` 带 `needs_recovery` → 挂载 rw 时 ext4 必须先由 jbd2 回放 journal（`recovery complete`）→ recovery 的 I/O 全部经过 hvisor-tool 的 virtio-blk 后端 → 单次 I/O 延迟被放大 → 回放耗时 ~51s。

### 4.2 为什么“慢”会这么夸张（待 QEMU 验证的假设）

1. **per-I/O 往返延迟大**：一次 I/O 要经过 3 次上下文/模式切换（guest → EL2 → 内核 → 用户态 → 内核 → EL2 → guest）+ IPI + eventfd + condvar 唤醒 + ioctl hypercall + vgic 注入，且 hvisor-tool 是单主循环 + 每设备一个 worker 线程。哪怕单次 I/O 只多 1–5 ms，jbd2 recovery 只要做几千次 I/O 就能到几十秒。
2. **同步/有序语义多**：journal recovery 写元数据时有 journal 顺序和 flush/barrier 要求，难以批量；QEMU 里可以对比“顺序大块读”（吞吐型，应很快）与“大量小同步元数据写”（延迟型，应很慢）来确认瓶颈是 latency-bound 而不是 throughput-bound。
3. **config 访问同样走陷入路径**：virtio 驱动的 status/feature/queue 配置读写是 `need_interrupt==0` 的同步请求，hvisor 在 EL2 忙等（`MAX_WAIT_TIMES`），所以连设备初始化/状态轮询都比普通 virtio 慢，这也能解释 `virtio backend is too slow` 告警与 zone1 内核启动到 `Run /init` 要花 29s（zone0 是 9.4s）。
4. **不是 ext4 参数问题**：`zone0_data` 同为 ext4、`needs_recovery` 同样置位，本地 eMMC 上 recovery 只花 0.1s；zone1 的只读 rootfs 也不慢。差异只在块设备传输路径。

---

## 5. QEMU 复现方案

目标：在 QEMU 里构造一个带 `needs_recovery` 的 16 GiB ext4 镜像作为 zone1 的 virtio-blk `vdb`（或等价的最小 zone1 Linux guest），测量 `mount /dev/vdb /data` 的时间，确认“慢”发生在 hvisor-tool 的 virtio-blk 路径上，并与普通 virtio-blk 对照。

### 5.1 制造一个带 `needs_recovery` 的 ext4 镜像（干净可复现）

```bash
# 1) 与板上完全一致的创建参数（build/make-disk-images.sh）
truncate -s 16G zone1_data.img
mkfs.ext4 -q -F -L zone1_data -m 0 zone1_data.img

# 2) 在任意 Linux guest（可用普通 QEMU + 任意 Linux kernel，或者直接用后面 hvisor 的 zone1）
#    里把它作为 virtio 盘挂载，写入足够多的元数据，制造未 checkpoint 的 journal 事务：
mount /dev/vdb /mnt
# 写大量小文件（造成大量目录项/inode/bitmap 元数据事务）
for i in $(seq 1 5000); do mkdir -p /mnt/d$((i%50)); echo $i > /mnt/d$((i%50))/f$i; done
sync                      # 提交 journal 事务
# 关键：不要 umount，立刻强杀 QEMU（kill -9 / QMP quit / 断电），
# 且在最后一次写入后 5s 内（jbd2 默认 commit interval=5s 后会自动 checkpoint，
# 想保留未 checkpoint 事务就趁早杀）
kill -9 <qemu-pid>
```

```bash
# 3) 确认镜像处于 needs_recovery：
dumpe2fs -h zone1_data.img 2>/dev/null | grep -E 'Filesystem features|Filesystem state'
# 期望 features 里有 needs_recovery；同时 fsck.ext4 -n 会提示 skipping journal recovery
```

> 也可以直接对现有板上的 `mmcblk0p10` 做镜像（`dd` 或从 zone1_data 分区拷出）来得到与现场完全一致的脏镜像——它的 journal/orphan 状态是多次硬杀累积出来的。

### 5.2 基线：普通 QEMU virtio-blk（对照）

用任意 Linux（建议同版本 6.1 内核）以 `-drive if=virtio,format=raw,file=zone1_data.img` 启动 guest，guest 内：

```bash
time mount /dev/vdb /mnt
dmesg | grep -E 'EXT4-fs \(vdb\)'
```

- 记录 `recovery complete` 到 `mounted` 的耗时（预期 **远小于 1s**，通常几十 ms）。
- 若同一镜像在普通 QEMU virtio-blk 上也很慢，说明是 ext4/journal 规模本身的问题，与 hvisor 无关；预期不会。

### 5.3 hvisor + hvisor-tool 复现（目标路径）

在 QEMU 的 hvisor 环境（hvisor + zone0 Linux + zone1 Linux，zone1 的 virtio-blk 由 zone0 的 hvisor-tool 后端提供）：

1. zone1 配置里给 `vdb` 挂上脏的 `zone1_data.img`（等价于板上 `zone1_data` 分区）；
2. 启动 zone1，抓 zone1 console（或 `dmesg`）：

   ```text
   EXT4-fs (vdb): recovery complete      ← 记时间 t1
   EXT4-fs (vdb): mounted filesystem ...  ← 记时间 t2
   ```
   `t2 - t1` 以及“Run /init → mounted”的差值应与板上同量级（板上是 29.16s → 80.68s，~51s；QEMU 的虚拟化开销不同，量级/趋势应一致）。
3. 同时收集以下指标，确认瓶颈在 virtio-blk 路径：

   | 位置 | 采集 | 关注点 |
   |---|---|---|
   | guest | `dmesg -T` 里 `recovery complete`/`mounted` 时间；`cat /sys/block/vdb/stat`（前后差值：读/写/flush 次数） | recovery 期间 I/O 次数（是否几千次量级）、flush 次数 |
   | guest | `blktrace /dev/vdb` 或 ftrace（`block_rq_issue`/`block_rq_complete`） | 单次 I/O 延迟分布、顺序 vs 随机的差别 |
   | zone0 | 对 `hvisor-tool`（`hvisor virtio start ...` 进程）`strace -c -p <pid>`、`/proc/<pid>/io` | `pread`/`pwrite`/`ioctl` 次数与总耗时；与 guest I/O 次数对照 |
   | zone0 | `iostat -x` 或对后端 img 文件做 `bpftrace`/`perf` | 用户态处理时间 vs 实际磁盘时间 |
   | hvisor 串口日志 | 搜 `virtio backend is too slow`，记录 `addr:`（`0xff9d0060`=vda blk InterruptStatus，`0xffa20060`=vdb blk） | 是否出现、出现频率、对应哪块盘 |

4. 同一环境里再做一个“干净盘”（`e2fsck -fy` 清掉 needs_recovery，或新建空 ext4）启动 zone1，确认 `mount /dev/vdb /data` 立刻完成、没有 50s 级别停顿——证明慢与 `needs_recovery` 的 journal recovery 强相关。
5. 建议加做的定性实验（确认 latency-bound）：
   - 在 guest 里挂载后做 `dd if=/dev/vdb of=/dev/null bs=1M count=1000`（大批量顺序读）：若吞吐不差，说明慢在“每次 I/O 的往返延迟”而不是带宽；
   - 在 guest 里对 vdb 做大量小文件创建 + `sync`（元数据事务多），对比耗时；
   - 对比 `vda`（只读 rootfs）首次读 vs `vdb` 的读延迟分布。

### 5.4 期望的复现结论

- 普通 QEMU virtio-blk：recovery < 1s；
- hvisor-tool virtio-blk：recovery 显著变慢（板上 ~51s），且 guest 报告的 I/O 次数 × 单次延迟 ≈ 总耗时；zone0 侧 hvisor-tool 的 pread/pwrite+ioctl+唤醒开销占主导（本地 eMMC 自身 I/O 时间占比小）；
- 若有 `virtio backend is too slow` 告警，地址落在 `0xff9d0060`/`0xffa20060`（config 空间读 `InterruptStatus`）。

---

## 6. 与 zone1 “早期挂死”（RCU stall）的区分

同一时间段还观察到另一种 zone1 起不来的现象，**与 ext4 无关**，复现/排查时不要混淆：

```text
[   88.682431] rcu: INFO: rcu_sched self-detected stall on CPU
[   88.682612] rcu:  3-....: (15000 ticks this GP) ...
CPU: 3 PID: 1 Comm: swapper/0 Not tainted 6.1.118 #2
pc : smp_call_function_many_cond+0x188/0x38c
Call trace:
 smp_call_function_many_cond
 kick_all_cpus_sync
 arch_jump_label_transform_apply
 __jump_label_update
 jump_label_update
 static_key_enable_cpuslocked
 static_key_enable
 crypto_algapi_init
 do_one_initcall → kernel_init_freeable → kernel_init
```

- 这是 PID 1 在 late initcall `crypto_algapi_init` 中改 static key，`kick_all_cpus_sync()` 给其它 vCPU 发 IPI（guest SGI）后**一直等不到其它 CPU 响应** → RCU stall，zone1 卡在 `Run /init` 之前。
- 与 ext4 journal recovery 的区别：那一类故障日志停在 `vendor storage`/`crypto_algapi_init` 附近、根本到不了 `Run /init`；而 ext4 慢的日志会正常走到 `Run /init` → `EXT4-fs (vda): mounted` → 等 50s → `EXT4-fs (vdb): recovery complete`。
- 怀疑方向：hvisor vgic 的 guest SGI（IPI）投递/唤醒路径（代码注释提到 guest SGI 通过 software state posted，见 `src/device/irqchip/gicv3/gic.rs`、`lr.rs`），与 QEMU 复现 ext4 问题无关。

---

## 7. 结论与后续建议

1. **结论**：ext4 journal recovery 在 hvisor-tool virtio-blk 上非常慢，根因在于该 virtio-blk 后端的 per-I/O 往返延迟（不是 ext4 配置，也不是磁盘损坏）。`needs_recovery` 由非正常关机（硬复位/杀 zone）引起；`e2fsck -fy`（未挂载时）清 journal/orphan/计数后，下次 mount 恢复正常速度。
2. **部署层面**：正常关机/停 zone 前尽量 `sync` + umount，避免每次启动都付 recovery 的几十秒代价；必须停 zone 前可在 zone1 内 `sync; umount /data` 再 `hvisor zone shutdown`。
3. **实现层面**（如果 QEMU 复现确认延迟瓶颈）：
   - 缩短 hvisor-tool blk 路径的每 I/O 往返：减少 IPI/eventfd/线程唤醒层级（例如 virtio 中断注入与队列处理批量化/合并、主循环直接处理 blk notify 而非唤醒 worker、或改成 kernel 内后端等）；
   - 缩短 hvisor EL2 对 config 访问的忙等路径（`virtio backend is too slow` 说明 cfg 往返本来就慢）；
   - 或者减少该路径上的同步 I/O 数量：zone1_data 改非 journal 方案、或给 /data 采用对 recovery 更友好的方案（需权衡崩溃一致性）。

---

## 8. 附录：关键原始数据

### 8.1 zone1 console 时间线（needs_recovery 时）

```text
[   29.151455] Run /init as init process
[   29.161101] EXT4-fs (vda): mounting with "discard" option, but the device does not support discard
[   29.162116] EXT4-fs (vda): mounted filesystem with ordered data mode. Quota mode: disabled.
[   80.675669] EXT4-fs (vdb): recovery complete
[   80.678741] EXT4-fs (vdb): mounting with "discard" option, but the device does not support discard
[   80.678987] EXT4-fs (vdb): mounted filesystem with ordered data mode. Quota mode: disabled.
[   81.453957] systemd-journald[186]: Collecting audit messages is disabled.
```

### 8.2 分区/工具状态

```text
# /dev/mmcblk0p10 (zone1_data 16 GiB ext4, 修复前)
Filesystem features: has_journal ... needs_recovery ...
Filesystem state:  clean
# fsck.ext4 -n:
Warning: skipping journal recovery because doing a read-only filesystem check.
zone1_data: clean, 1321/1048576 files, 145744/4194304 blocks

# e2fsck -fy 后:
Filesystem features: has_journal ... (无 needs_recovery)
Filesystem state:  clean
zone1_data: 1321/1048576 files (0.4% non-contiguous), 147831/4194304 blocks

# /dev/mmcblk0p8 (zone0_data) 同时带 needs_recovery，但本地 eMMC recovery 仅 ~0.1s：
[    9.688068] EXT4-fs (mmcblk0p8): recovery complete
[    9.688336] EXT4-fs (mmcblk0p8): mounted filesystem with ordered data mode.
```

### 8.3 hvisor-tool 请求路径关键源码位置

- `hvisor/src/device/virtio_trampoline.rs`
  - `mmio_virtio_handler`（~L70）：非 root zone MMIO trap，压 `req_list` + IPI；
  - `cfg` 等待循环与 `virtio backend is too slow` 告警（~L119–L130），`MAX_WAIT_TIMES = 100_000_000`（`src/consts.rs`）；
  - `check_need_wakeup_and_send_ipi`（~L140）、`push_req`（~L270）、`need_wakeup`（~L238）。
- `hvisor-tool/linux/daemon/virtio/virtio.c`
  - `virtio_handle_req`（~L985）、`virtio_finish_cfg_req`（~L978）、`virtio_mmio_write`（~L691，`QUEUE_NOTIFY` 0x50 调用 `notify_handler`）；
  - `handle_virtio_requests` / `consume_pending_requests`（~L1100–L1330，epoll + eventfd + Dekker need_wakeup 握手）。
- `hvisor-tool/linux/daemon/virtio/devices/blk/virtio_blk.c`
  - `blkproc_thread`（~L252）：worker 线程，`virtq_blk_handle_one_request` → `pread/pwrite` → `virtio_inject_irq()`（`ioctl(HVISOR_FINISH_REQ)`）；
  - `virtio_blk_notify_handler`（~L414）：主线程收到 QUEUE_NOTIFY 后 `pthread_cond_broadcast` 唤醒 worker。
- `hvisor-tool/linux/driver/hvisor_main.c`
  - `virtio_irq_handler`（~L509）：IPI IRQ → `eventfd_signal()` 唤醒用户态 daemon；
  - `hvisor_map`（~L453）：`/dev/hvisor` mmap 出 `virtio_bridge` 共享页（`req_front/req_rear/res_front/res_rear/cfg_flags/cfg_values/need_wakeup`）。
- `hvisor/abi/src/hypervisor/virtio.rs`：`HvVirtioBridge` 结构（`MAX_REQ=32`、`MAX_CPUS=32`、`MAX_DEVS=128`）。
