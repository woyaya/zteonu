# zteonu-fw

为中兴 GPON 光猫（ZXHN F7005MV3 及兼容机型）生成替换用 `osgi.img` 的固件构建系统。

目录

1. [项目背景](#1-项目背景)
2. [总体结构](#2-总体结构)
3. [编译与配置](#3-编译与配置)
4. [新增模块](#4-新增模块)
5. [现有模块](#5-现有模块)
6. [文档索引与许可](#6-文档索引与许可)

## 1. 项目背景

### 1.1 设备上的 osgi.img

目标设备（ZXHN F7005MV3，aarch64 内核 Linux 5.4.196，32 位 ARM 用户态，BusyBox 1.17.2，glibc 2.26）的原厂固件里，`/usr/java` 是一个只读的 squashfs，镜像文件叫 `osgi.img`，里面是 OSGi/Felix Java 容器。启动时设备自己的守护进程 `osgid`（root）fork 出子进程，把它降权为 `osgi` 用户（uid 58327，没有任何 capability），再 `execve("/usr/java/bin/java", ...)` 运行 Felix。设备的根文件系统是只读的，没有 `su`、`sudo`、cron，也没有让用户在 rootfs 之外开机执行 root 命令的通用钩子。

### 1.2 本项目做了什么

本项目生成一个替换用的 `osgi.img`，不带 JVM，换成一套小型的运行环境：

- `/usr/java/bin/java` 是 [wrapper](wrapper/README.md)：一个 setuid-root 的 ELF。它让 `osgid` 看到它期待的 `java` 进程，同时把 root 权限接过来，运行一次启动脚本 `rcS`，再 `exec` 服务管理器；
- [supervisor](supervisor/README.md) 是服务管理器，同一个二进制的另一个名字 `systemctl` 是它的命令行客户端；
- 其余是可选的功能模块：smartdns、clash、openssh-server、mosquitto 等，各自带一个服务脚本，由 supervisor 管理。

得到的 `osgi.img` 是 squashfs，挂载在设备的 `/usr/java`（只读），位置与原厂镜像完全相同。

### 1.3 目标平台和约束

- 内核是 aarch64，但用户态是 32 位 ARM（ARM EABI soft-float，动态加载器 `/lib/ld-linux.so.3`，glibc 2.26）。默认的 `arm64` 模式用 `aarch64-linux-gnu` 工具链（硬浮点，AArch64 只有这一种浮点 ABI）；`arm` 模式用 `arm-linux-gnueabihf` 工具链（硬浮点，指令集 armv7），镜像里的 ELF 都是 ELF32 ARM（见 3.9）。
- 参考设备：ZXHN F7005MV3，Linux 5.4.196，BusyBox 1.17.2；
- 镜像挂载点固定为 `/usr/java`，仓库里的服务脚本和配置文件直接写 `/usr/java` 这个字面路径；
- 设备的 `/etc`、`/root` 只读。需要可写、可持久化的配置放在 `/userconfig`（设备上必须已存在且可写）；
- 镜像里的程序的 C 库：`arm`、`arm64` 模式把 glibc 2.35 和加载器放进镜像（`/usr/java/lib`），不依赖设备的 libc。

**不在范围内：** 把生成的 `osgi.img` 刷入或挂载到真实设备上。设备侧的部署办法见设备分析文档。

## 2. 总体结构

### 2.1 启动链

```text
osgid ──▶ /usr/java/bin/java（wrapper，setuid root）
              │  清空环境，只设置 PATH 和 ROOT_DIR（=/usr/java）
              ├─ 运行一次 rcS（先找 CONFIG_DIR/etc/rcS，没有则用 /usr/java/etc_ro/rcS，每次开机一次）
              │     /usr/java/etc：overlay（lower=etc_ro，upper=/userconfig/etc），失败则 bind；再跑 firstboot
              └─ exec /usr/java/sbin/supervisor --root /usr/java（同一个 PID）
                      │  读 /usr/java/etc/init.d/<服务脚本>
                      │  读 /usr/java/etc/rc.d/Sxx、Kxx 链接（启用状态）
                      └─ 按 S 顺序启动已启用的服务，监督它们，按 K 顺序停止
```

- 服务脚本在 `/usr/java/etc/init.d`（合并视图，只读层来自镜像）。镜像生成时，每个服务的 `Start`/`Stop` 头部会被读取，并在 `/usr/java/etc_ro/rc.d` 里创建 `S<nn><服务>`、`K<nn><服务>` 符号链接（相对目标 `../init.d/<服务>`），所以**镜像里的服务默认全部启用**，设备开机后即运行。要停用某个服务，用 `systemctl disable <服务>`，它删除可写层里的链接并遮住镜像里的链接。
- 镜像里原来的 `/etc` 内容全部在 `etc_ro/` 下。`/usr/java/etc` 在镜像里是空目录，只作为挂载点；开机后它是 overlay 合并视图（失败时是 `/userconfig/etc` 的 bind）。
- 详细的启动流程、环境和 `rcS` 规则见 [wrapper/README.md](wrapper/README.md)；服务脚本格式、生命周期和 `systemctl` 命令见 [supervisor/README.md](supervisor/README.md)。

### 2.2 仓库布局

```text
.
├── Makefile              构建调度（所有逻辑都在这一个文件的 Make 宏和规则里，没有辅助脚本）
├── config_default        默认的模块选择
├── config.env            设备级设置（etc 前缀、root 的家目录）
├── .config               用户当前的模块选择（生成）
├── dl/                   下载的源码压缩包，只放压缩包（生成；clean/distclean 不删除）
├── build.mk              构建规则（由顶层 Makefile 引入）
├── tools/                构建辅助脚本：preflight、bundle-libs、check-image、deploy、device_tftp
├── build/<MODE>/         解压后的源码、编译输出、每个模块的状态（生成，每种模式一个目录）
├── rootfs/               项目级基础 rootfs 层（源码目录，非生成）
├── output/<MODE>/rootfs/ 组装好的 rootfs（squashfs 的源，生成）
├── output/osgi-<MODE>.img 最终的 squashfs 镜像（output/osgi.img 指向最近构建的一个）
│
├── supervisor/           模块：服务管理器 + systemctl 客户端
├── wrapper/              模块：setuid-root 的 /bin/java
├── zlib/                 模块：zlib 压缩库（被依赖）
├── openssl/              模块：OpenSSL（被依赖）
├── smartdns/             模块：smartdns DNS 转发器（依赖 openssl）
├── clash/                模块：clash/mihomo 代理（预编译二进制）
├── openssh-server/       模块：OpenSSH 服务端（依赖 zlib、openssl）
├── mosquitto/            模块：Mosquitto MQTT broker
└── zerotier/             模块：ZeroTier（默认关闭）
```

**模块** 就是任何包含 `config.mak` 的顶层目录。模块可以另带：`rootfs/` 子目录（原样复制进最终 rootfs）、`patches/`（解压后自动应用的补丁）和 `config.env`（只对本模块生效的设备级设置覆盖）。新增模块不需要改 Makefile。

### 2.3 设备上的目录

| 路径 | 内容 |
|---|---|
| `/usr/java` | 本项目的镜像，只读 squashfs |
| `/usr/java/bin/java` | wrapper（模式 `4755`） |
| `/usr/java/sbin/supervisor`、`/usr/java/sbin/systemctl` | 服务管理器和它的客户端（同一文件的硬链接） |
| `/usr/java/etc_ro/rcS` | 开机运行一次的脚本 |
| `/usr/java/etc/init.d/<服务>` | 服务脚本（合并视图；镜像里是 `etc_ro/init.d/<服务>`） |
| `/usr/java/etc_ro/firstboot/` | 首次开机脚本（默认配置、主机密钥） |
| `/usr/java/etc/` | 空的挂载点，开机时挂载 overlay（失败则 bind `/userconfig/etc`） |
| `/userconfig` | 可写、可持久化的配置目录 |
| `/usr/java/etc_ro/rc.d/` 里的 `S<nn><服务>`、`K<nn><服务>` | 镜像生成时创建的默认链接 |
| `/userconfig/etc/rc.d/` | `systemctl enable`/`disable` 对可写层的改动（经 `/usr/java/etc/rc.d` 可见） |
| `/tmp/supervisor` | supervisor 的运行时状态和控制 socket |

### 2.4 `rootfs/` 的组装顺序

`make rootfs`（默认的 `make` 也包含这一步）把三层内容依次复制进 `output/rootfs/`，后一层覆盖前一层的同名文件：

1. **顶层 `rootfs/`**：项目级基础层，放不属于任何单个模块的内容（例如 `etc/rcS`）。直接编辑，不是生成的；
2. 每个启用模块的 **staged `install/`** 输出（即 `MOD_INSTALL` 的产物）；
3. 每个启用模块自己的 **`rootfs/`** 覆盖层。

所以模块自己的 `rootfs/` 始终优先于顶层基础层和它自己的 `install/` 输出：模块可以用 `<模块>/rootfs/` 下的文件覆盖项目级默认值，或覆盖自己构建系统的默认输出。

之后依次做：所有 ELF 做 `strip --strip-unneeded`；删除只对构建主机有用的文件（静态库 `.a`、C/C++ 头文件、man 手册、pkg-config/CMake 元数据）；去掉整棵树的 group/other 写权限；把 `/bin/java` 设为 `4755`。清理只在顶层 Makefile 的 `PRUNE_ROOTFS` 宏里做一次，模块不需要、也不应该自己去抑制这些文件。
最后把 `etc/` 改名为 `etc_ro/`（镜像里的全部 `/etc` 内容都只读），再留下一个空的 `etc/` 作为挂载点，开机时 `rcS` 在它上面挂载 overlayfs（失败则 bind `/userconfig/etc`）。`tools/check-image.sh` 检查 `etc_ro/rcS` 可执行、`etc/` 为空。

## 3. 编译与配置

### 3.1 准备

构建模式由 `MODE` 决定，默认 `arm64`：

| 模式 | 工具链 | C 库 | 在哪里构建 |
|---|---|---|---|
| `arm64`（默认） | 主机 `aarch64-linux-gnu-gcc`（硬浮点，AArch64 的唯一浮点 ABI） | 镜像自带 glibc 2.35 和 `ld-linux-aarch64.so.1` | 主机 |
| `arm` | 主机 `arm-linux-gnueabihf-gcc`（硬浮点，Ubuntu 22.04，gcc 11；`FLOAT_ABI=soft` 时为 `arm-linux-gnueabi-gcc`） | 镜像自带 glibc 2.35 和加载器 `ld-linux-armhf.so.3`（软浮点时为 `ld-linux.so.3`），放在 `/usr/java/lib` | 主机 |

开始构建前，`tools/preflight.sh` 检查所需工具。缺了什么，它会打印 `sudo apt-get install -y ...` 命令并停止。

```sh
make                        # 构建 arm64（默认）
make MODE=arm               # 32 位 ARM 镜像（arm32 也可以）
make MODE=arm64             # 同上
make MODE=all               # 两种模式依次构建
make deploy                 # 把 output/osgi-*.img 传到设备的 U 盘（见 3.8）
```

`openssh-client` 提供主机上的 `ssh-keygen`，openssh-server 模块用它生成 root 的密钥（见 3.4）。换其他工具链前缀：`make CROSS_COMPILE=<前缀>`；bundle 模式（`arm`、`arm64`）会从该前缀的 sysroot 取 C 库。

### 3.2 命令

```sh
make default         # 用 config_default 生成 .config
make config          # （可选）交互式选择要构建的模块
make download        # 把源码压缩包下载到 dl/（不解压）
make                 # 默认目标（MODE=arm64）：构建启用的模块 → 组装 output/arm64/rootfs → 生成 output/osgi-arm64.img
make MODE=arm        # 同样的流程，换成 arm 模式
make MODE=all        # 两种模式依次构建
```

其他目标：

```sh
make modules         # 只构建所有启用的模块
make rootfs          # modules，再组装 output/rootfs，不生成镜像
make image           # 只把现有的 output/<MODE>/rootfs 打包成 output/osgi-<MODE>.img，不构建、不组装
make save            # 把当前 .config 写回 config_default
make <模块名>        # 只构建一个模块（和它的 MOD_DEPENDS），如 make smartdns
make clean           # 删除 build/ 和 output/（所有模式，保留 dl/）
make distclean       # clean，并删除 .config（保留 dl/）
make distclean-dl    # 删除 dl/（下载缓存），只在明确需要时使用
make lint            # 对仓库里编写的 shell 脚本运行 shellcheck
make list-modules    # 列出发现的模块和启用的模块
make help            # 列出所有目标
make V=1 <目标>      # 打印完整命令（默认 V=0，每步一行）
```

构建请**串行**进行，不支持 `-j`；也不要在构建进行的同时执行 `make clean`。

### 3.3 选择模块：`config_default` 和 `.config`

每个模块一行 `CONFIG_<模块名>=y|n`。`make default` 把 `config_default` 复制成 `.config`，`make config` 逐个询问，`make save` 把 `.config` 写回 `config_default`。`supervisor` 和 `wrapper` 是必需的核心，不要关闭。被依赖的库（`zlib`、`openssl`）要和依赖它们的功能模块一起开启。

### 3.4 `config.env`：设备级设置

`config.env` 保存不止一个模块关心的设备设置，只有 `KEY=value` 行（等号两边没有空格，没有引号，没有 `$`），所以它既是合法的 Makefile 语法，也是合法的 shell 环境文件。

| 键 | 默认值 | 含义 |
|---|---|---|
| `ROOT_PREFIX` | `/usr/java` | 镜像在设备上的挂载点。可写的 etc 是 `$(ROOT_PREFIX)/etc`（rcS 把它做成 overlay，失败则 bind 或 tmpfs）；模块里要指向它的路径写成 `$(ROOT_PREFIX)/etc/foo` |

这些只是软件被构建、被配置成使用的路径。可写配置的持久存储是 `CONFIG_DIR`（默认 `/userconfig`，由 wrapper 解析，见 wrapper/README.md），它在设备上必须已存在且可写，rcS 会在里面建 `etc` 和 `work`。

一个键对模块有两种用法：

- **`config.mak` 里的 `$(KEY)`**：读 `config.mak` 时展开，例如 `--sysconfdir=$(ROOT_PREFIX)/etc/ssh`；
- **`rootfs/` 下任何文本文件里的 `@KEY@`**：组装镜像时替换（模块自己的和顶层的 `rootfs/` 都适用）。二进制文件不会被动，文件模式保持不变。只有在某个 `config.env` 里定义过的键才会被替换，其他的 `@xxx@` 原样保留。因此这样的文件只能在构建出的镜像里使用，不能直接在源码树里用。

**模块级覆盖：** 模块目录里可以有自己的 `config.env`，格式相同，只对该模块覆盖顶层的值，也可以定义自己的键（在 `config.mak` 里直接赋值也行）。两者都不会影响其他模块。

**改了 `config.env` 之后要重新构建受影响的模块**（`make clean`，或删掉 `build/<模块>/.stamps`）。单独 `make rootfs` 只会重新替换 `@KEY@` 文本，不会重新编译，一个把路径编译进去的二进制就会和旁边的文件对不上。

**OpenSSH 与 root 的家目录。** 本构建不修改 OpenSSH 对 root 家目录的认识，它仍是 `/etc/passwd` 里的值（通常是只读的 `/root`）。这样做没问题，因为这里只用入站的 sshd/scp，从不以 root 身份用 `ssh`/`scp` 客户端连出去（那种场景才需要 `~` 可解析，例如 `known_hosts`）。唯一需要 root 家目录的 `AuthorizedKeysFile` 在 `sshd_config` 里被指向 `$(ROOT_PREFIX)/etc/root/.ssh/authorized_keys`（绝对路径，sshd 解析它时不查 passwd）。首次开机脚本 `10-sshd` 在那里没有 `authorized_keys` 时，从镜像的 `root/.ssh` 拷贝一份。如果以后要以 root 用本模块的 `ssh`/`scp` 连出去，就要重新加上家目录的重定向，或给每次调用显式传 `-o UserKnownHostsFile=...`、`-i ...`，否则只读的 `/root` 会让主机密钥缓存悄悄失效。

**root 的 `authorized_keys` 和私钥。** 镜像里必须带一份 `root/.ssh/authorized_keys`，否则只能靠密码登录。设备上的 sshd 读 `$(ROOT_PREFIX)/etc/root/.ssh/authorized_keys`（即可写的 etc 视图里的 `/usr/java/etc/root/.ssh/authorized_keys`），首次开机脚本 `10-sshd` 在那里没有 `authorized_keys` 时，从镜像的 `root/.ssh` 拷贝一份。openssh-server 的 `MOD_INSTALL` 保证镜像里有这个文件：

- 如果已经有 `authorized_keys`，就不动。检查的位置是顶层 `rootfs/root/.ssh/authorized_keys` 和本模块的 `openssh-server/rootfs/root/.ssh/authorized_keys`。想用自己的公钥，就放在其中一处；
- 否则生成一对 ed25519 密钥（已有私钥则复用）。**公钥写到顶层 `rootfs/root/.ssh/authorized_keys`**（源码树里，每次构建都会叠加进镜像）。**私钥放在工程目录 `openssh-server/root_id_ed25519`**（不在会被 `make clean` 清掉的 `build/` 里），不生成 `.pub` 文件。重新构建后镜像仍然接受同一把密钥。私钥已经加入 `.gitignore`，不要提交；公钥不是机密，可以提交；
- 组装 rootfs 时统一设置权限：`root` 和 `root/.ssh` 为 `0700`，其中的文件为 `0600`。所有者在打包时由 `mksquashfs -all-root` 统一设为 root:root（构建主机不是 root，不能 `chown`）。

登录：`ssh -i openssh-server/root_id_ed25519 root@<设备>`。想换密钥：删掉 `openssh-server/root_id_ed25519*` 和 `rootfs/root/.ssh/authorized_keys`，再删掉 `build/openssh-server/.stamps/install` 重新 `make`。

### 3.5 源码获取：`dl/` 与 `build/`

获取一个模块的源码分两步，各自写入固定的目录：

| 步骤 | 目标 | 写入 | 内容 |
|---|---|---|---|
| 下载 | `make download` | `dl/<模块>/` | 只有下载下来的东西：服务器给的发布压缩包原样，或（`.git` URL）一个没有工作树的 *bare* 仓库 |
| 解压 | `make <模块>` 的一部分 | `build/<模块>/src` | 解压后的源码，也是模块被配置和编译的地方 |

因此 `dl/` 里从不放解压的源码和编译产物；`make clean`（删 `build/`）再构建会从 `dl/` 重新解压，不用访问网络。解压总是从空的 `build/<模块>/src` 开始，构建不会继承之前的状态。`make download FORCE=1` 重新下载。

`SRC_URL` 优先用发布压缩包而不是 git 地址（smartdns 用 `.../archive/refs/tags/<tag>.tar.gz`）。发布压缩包通常只有一个顶层目录，会被剥掉。

**补丁。** `<模块>/patches/*.patch` 按文件名顺序在解压后立刻用 `patch -p1` 应用。解压总是全新的，所以补丁不会被应用两次。

因为源码解压在本仓库的 `build/` 里，会问 git 自己版本的源码树（`git describe` 等）得到的是**本仓库**的答案。smartdns 就是这样，所以它的 `config.mak` 里有 `NO_GIT_VER=1`。

### 3.6 成果

每种模式生成 `output/osgi-<MODE>.img`（`output/osgi.img` 指向最近构建的一个），`output/<MODE>/rootfs/` 是它的内容。镜像是 squashfs（`-comp gzip -no-xattrs -all-root`，所有文件属主是 root）。打包前 `tools/check-image.sh` 检查每个 ELF：类型和机器码（ELF32 ARM 或 ELF64 AArch64）、解释器、依赖的库能否在镜像里找到、依赖镜像内库的程序是否有 RUNPATH；bundle 模式还检查 `-z nodefaultlib`。检查不过就不生成镜像。想试一个改动，把镜像挂载到 `/usr/java` 本身，而不是别的地方：

```sh
umount /usr/java
mount -o loop /path/to/osgi.img /usr/java
```

这和 `osgid` 在原厂固件里替换镜像的方式一致，不需要构建系统的特殊支持。

### 3.7 测试

```sh
make -C supervisor test     # supervisor 和 systemctl 的测试，不需要 root
smartdns/test.sh            # smartdns 服务脚本的测试（需要先 make -C supervisor）
```

### 3.8 传到设备的 U 盘（不运行）

`tools/deploy.sh` 把镜像传到设备的 U 盘（`/mnt/usb2_1`）。镜像不会在设备上运行。流程：

1. 把镜像复制到 TFTP 服务器的 `/srv/tftp/`（主机 `DEPLOY_SSH_HOST`，默认 `Oect`），名字是 `zteonu-stage-<镜像名>`；
2. `tools/device_tftp.py` 通过设备的 telnet（`DEVICE_TELNET`，默认 `127.0.0.1:8023`）以 root 登录，检查 U 盘已挂载且空间足够，然后用 busybox `tftp` 把文件取到 `/mnt/usb2_1/<镜像名>` 并比对 md5。同名文件默认不覆盖（设 `DEPLOY_OVERWRITE=1` 才覆盖）；
3. 删除 TFTP 服务器上的暂存文件（失败时也删）。

登录密码从环境变量 `DEVICE_PASSWORD` 读取，没有设置时在终端询问，不写入仓库。

```sh
DEVICE_PASSWORD=... tools/deploy.sh output/osgi-arm.img output/osgi-arm64.img
make MODE=all && make deploy       # 构建两种模式，再传输到设备的 U 盘
```

### 3.9 32 位 ARM：浮点 ABI、指令集与性能

`arm` 模式（32 位 ARM）有两个构建选项：浮点调用约定和指令集。两者都可以用环境变量或 make 参数指定，写法等价。同时给出时 make 参数优先。

| 变量 | 取值 | 默认 | 作用 |
|---|---|---|---|
| `FLOAT_ABI` | `hard`、`soft` | `hard` | 浮点调用约定。`hard` 用 VFP 寄存器传参，工具链 `arm-linux-gnueabihf-`，镜像加载器 `ld-linux-armhf.so.3`。`soft` 不生成浮点指令，工具链 `arm-linux-gnueabi-`，加载器 `ld-linux.so.3`。 |
| `ARM_ARCH` | `armv7`、`armv6`；也接受 gcc 的 `-march` 名 `armv7-a`、`armv6zk` | `armv7` | 指令集。`armv7` 是 `-march=armv7-a`，`armv6` 是 `-march=armv6zk`（ARM1176，VFPv2，用于移植到 ARMv6 设备；在本设备上 zerotier 不能运行，见 3.9 的 armv6 说明）。所有模块都用这个 `-march`，zerotier 也跟随它。 |
| `ARM_MARCH` | gcc 的 `-march` 名 | 由 `ARM_ARCH` 算出 | build.mk 设置后作为环境变量传给模块（模块的 `config.mak` 可以读取）。不需要手动设置。 |

```sh
make MODE=arm                                 # 硬浮点，armv7（默认的 arm 变体）→ output/osgi-arm.img
make MODE=arm FLOAT_ABI=soft                  # 软浮点 → output/osgi-arm-soft.img
ARM_ARCH=armv6 make MODE=arm                  # armv6zk → output/osgi-arm-armv6.img
make MODE=arm ARM_ARCH=armv6 FLOAT_ABI=soft   # 两者都改 → output/osgi-arm-soft-armv6.img
```

每个变体有自己的构建目录，切换变体不需要 `make clean`。默认变体保持原来的名字：

| 设置 | 构建目录 | 镜像 |
|---|---|---|
| 默认 | `build/arm/` | `output/osgi-arm.img` |
| `FLOAT_ABI=soft` | `build/arm-soft/` | `output/osgi-arm-soft.img` |
| `ARM_ARCH=armv6` | `build/arm-armv6/` | `output/osgi-arm-armv6.img` |
| 两者都改 | `build/arm-soft-armv6/` | `output/osgi-arm-soft-armv6.img` |

`arm64` 没有这两个选项。

**工具链。** 硬浮点需要 armhf 工具链；软浮点需要 armel 工具链（见 3.1 的 preflight）。硬浮点的安装命令：

```sh
sudo apt-get install -y gcc-arm-linux-gnueabihf binutils-arm-linux-gnueabihf \
    libc6-armhf-cross libc6-dev-armhf-cross linux-libc-dev-armhf-cross \
    libgcc-s1-armhf-cross libatomic1-armhf-cross libgcc-11-dev-armhf-cross
```

**armv6 的说明。** armv6（ARM1176，FPU 为 VFPv2）是本项目保留的目标，用于把软件移植到其他 ARMv6 设备。`ARM_ARCH=armv6` 构建的镜像在 armv6 设备上不需要任何屏障仿真。

但本设备是 Cortex-A53（ARMv8 的 AArch32 状态），内核 5.4.196 没有 CP15 屏障仿真（`/proc/sys/abi/cp15_barrier` 不存在）。gcc 为 ARMv6 生成的内存屏障是 `mcr p15, 0, rN, c7, c10, 5`。这条指令在 ARMv7 及以后的 CPU 上被标为弃用，需要内核仿真才能执行。在本设备上，armv6 镜像中的 `zerotier-one`（含 2436 条这样的指令）启动后以 SIGILL 退出，设备日志中 zerotier 的 `signal=4` 即此现象。因此：

- 在本设备上使用默认的 `armv7`。它的屏障是 `dmb`，默认镜像的 `zerotier-one` 中没有任何 CP15 屏障指令。
- `ARM_ARCH=armv6` 时构建会打印警告。armv6 镜像的 32 个 ELF 中有 4 个含 CP15 屏障，其中 `zerotier-one` 有 2436 处。

**zerotier 的编译参数。** 硬浮点时 ZeroTier 用 `-march=$(ZT_ARM_ARCH) -marm -mfpu=$(ZT_ARM_FPU)`：armv7 为 `-mfpu=vfpv3-d16`，armv6 为 `-mfpu=vfp`（VFPv2）。软浮点时用 `-march=$(ZT_ARM_ARCH) -mfloat-abi=soft`。`ZT_ARM_ARCH` 由 `ARM_MARCH` 决定，默认 `armv7-a`（`zerotier/config.mak` 与 `zerotier/patches/0003-*`）。

**占用与性能对比。** 五种构建都是镜像构建（`make`、`ARM_ARCH`、`FLOAT_ABI`）的实际输出，在主机上从当前源码构建。性能测试程序是 `tools/fpbench/fp.c`，每个 ARM 变体的编译参数与镜像构建的 `TARGET_FLAGS` 相同，优化级别统一为 `-O3`；arm64 用工具链默认目标。测试在设备（Cortex-A53，内核 5.4.196）上运行，每项运行 3 次取平均。

镜像占用（镜像是压缩后的 squashfs 文件；rootfs 是解压后的目录大小）：

| 构建 | 镜像文件 | 解压后 rootfs | ELF 文件数 |
|---|---|---|---|
| arm 硬浮点，armv7（默认） | 7,725,056 字节（7.4 MiB） | 15,554,090 字节（14.8 MiB） | 32 |
| arm 硬浮点，armv6（`ARM_ARCH=armv6`） | 8,089,600 字节（7.7 MiB） | 18,171,394 字节（17.3 MiB） | 32 |
| arm 软浮点，armv7（`FLOAT_ABI=soft`） | 8,146,944 字节（7.8 MiB） | 18,885,070 字节（18.0 MiB） | 32 |
| arm 软浮点，armv6（`FLOAT_ABI=soft ARM_ARCH=armv6`） | 8,200,192 字节（7.8 MiB） | 18,913,690 字节（18.0 MiB） | 32 |
| arm64 | 9,355,264 字节（8.9 MiB） | 22,136,506 字节（21.1 MiB） | 32 |

浮点性能（基准程序：1000 万次双精度乘加循环，静态链接，不依赖 libc，只用 Linux 系统调用；`基准二进制` 列是它在各构建下的大小）：

| 基准程序 | 编译参数（与镜像相同，`-O3`） | 基准二进制 | 耗时（平均） | 相对硬浮点 armv7 |
|---|---|---|---|---|
| 硬浮点，armv7 | `-march=armv7-a -mfpu=vfpv3-d16 -mfloat-abi=hard` | 1840 字节 | 163.3 ms | 1.00× |
| 硬浮点，armv6 | `-march=armv6zk -marm -mfpu=vfp -mfloat-abi=hard` | 2176 字节 | 153.5 ms | 0.94× |
| 软浮点，armv7 | `-march=armv7-a -mfloat-abi=soft` | 4324 字节 | 2.946 s | 18.0× |
| 软浮点，armv6 | `-march=armv6zk -marm -mfloat-abi=soft` | 4332 字节 | 2.887 s | 17.7× |
| arm64 硬浮点 | 工具链默认（armv8-a） | 2584 字节 | 133.1 ms | 0.82× |

单次数据（ms）：硬浮点 armv7 163.2、163.2、163.3；硬浮点 armv6 153.6、153.7、153.4；软浮点 armv7 2964.6、2942.1、2931.6；软浮点 armv6 2886.1、2884.0、2890.8；arm64 硬浮点 133.2、133.0、133.1。所有构建的校验值相同（`4290baadd69e77de`），说明 ABI 和指令集没有改变计算结果。

说明：

说明：

- 硬浮点比软浮点快约 18 倍（armv7）。软浮点时每个运算都调用一次 libgcc（`__aeabi_dmul` 等），硬浮点直接执行 VFP 指令。
- 软浮点时 armv6 和 armv7 只差约 2%，因为时间主要花在 libgcc 的浮点函数中。
- 硬浮点时 armv6 比 armv7 快约 6%。两者的内层循环 VFP 指令几乎相同，原因没有确定。ARM 状态与 Thumb-2 的差异已经排除（同样是 armv7，两者只差约 0.3%）。
- arm64 比 ARM 硬浮点快约 19%。这个差异同时包含编译器版本、AArch64 指令集和 `-O3` 默认的融合乘加（`fmadd`），没有分离各自的影响。
- arm64 只有一种浮点 ABI，`FLOAT_ABI` 不适用于它（构建中该变量为空）。
- 这只是一个运算循环。sshd、smartdns、zerotier 这些服务几乎不做浮点运算，所以整机的体感差异不一定有这么大。用这些数字决定是否采用硬浮点时要注意这一点。

复现（输出 `output/fpbench/b_*`，五个变体）：

```sh
sh tools/fpbench/build.sh
```

二进制是独立的静态程序，可以直接复制到设备的 `/tmp` 运行，不属于镜像。

## 4. 新增模块

最少需要新建一个顶层目录 `<模块名>/`，里面放 `config.mak`；可选 `rootfs/`、`patches/`、`config.env`。然后在 `config_default` 里加一行 `CONFIG_<模块名>=y|n`，`make default` 重新生成 `.config`。

### 4.1 `config.mak`

`config.mak` 是顶层 Makefile `include` 的 Makefile 片段，定义：

- **`SRC_URL`**：上游地址或本地路径。源码类型（`git`、`http`/`https`、`file`）从它自动推断，不需要另外的字段：
  - 以 `.git` 结尾，或以 `git://`、`git@` 开头 → git；
  - 以 `http://`、`https://` 开头 → http；
  - 以 `file://` 开头，或是绝对路径（`/...`）、裸的相对路径 → file（裸相对路径按模块自己的目录解析，例如 `SRC_URL = wrapper.c` 找的是 `config.mak` 旁边的 `./wrapper.c`）。
- **`SRC_REF`**：（仅 git）可选的提交或引用。
- **`MOD_CONFIGURE`、`MOD_BUILD`、`MOD_INSTALL`**：shell 命令片段，任何一个留空就退回默认值（分别是 `./configure`、`make`、`make DESTDIR=... install`）。在这些片段里，shell 变量按普通 Makefile 配方的写法，写**两个**美元符号（如 `$$MOD_DIR`），这样它们能躲过 Make 的解析期展开，到 shell 时是 `$MOD_DIR`。可用的变量：
  - `$$MOD_NAME`：模块名；
  - `$$MOD_DIR`：模块在仓库里的目录；
  - `$$MOD_SRC_DIR`：解压后的源码树 `build/<模块>/src`；
  - `$$MOD_BUILDDIR`：模块私有的构建输出目录；
  - `$$MOD_INSTALLDIR`（也可用 `$$MOD_INSTALL`）：staged 安装根，把它当作 `DESTDIR`。这些 staging 树之后由 `make rootfs` 聚合成最终的 `output/rootfs/`；
  - `$$CC`、`$$STRIP`、`$$CROSS_COMPILE`、`$$ARCH`、`$$HOST_CC`：工具链。
  - 单个美元符号加括号的 `$(SOME_VAR)` 是普通 Make 变量，在解析 `config.mak` 时展开，适合把版本号固定到下载地址里：`SRC_URL = .../pkg-$(PKG_VER).tar.gz`。
- **`MOD_DEPENDS`**：（可选）本模块依赖的其他模块，空格分隔。它们是真正的 Makefile 前置条件，所以 `make <本模块>` 会先构建依赖；写错的依赖名会以 Make 自己的 “No rule to make target” 报错。

`openssh-server/config.mak` 是同时用到两种转义（解析期的 `$(VERSION)` 和 shell 期的 `$$VAR`）的例子。`wrapper/config.mak` 是最短的“源码就在模块目录里”的例子。

### 4.2 安装路径约定

`$$MOD_INSTALLDIR` 和模块自己的 `rootfs/` 覆盖层都代表**最终镜像的根**：手写的 `rootfs/etc/foo` 在设备上就是 `/usr/java/etc/foo`。所以传给模块自己的构建系统的 `--prefix=`、`--sysconfdir=`、`prefix=` 等，在 `MOD_CONFIGURE`/`MOD_BUILD` 里必须**不带** `/usr/java` 前缀（例如 `--prefix=/usr/openssl`，而不是 `--prefix=/usr/java/usr/openssl`）。

唯一的例外是设备开机之后（squashfs 已经挂载在 `/usr/java`）才被读取的东西：服务脚本的正文、或者一个指向另一个已安装文件的配置文件，它们要把 `/usr/java` 前缀原样写出来。

### 4.3 提供服务

模块要作为服务运行，**不在 `config.mak` 里声明**，而是在 `<模块>/rootfs/etc/init.d/<服务>` 下手写一个服务脚本。脚本头部注释携带设置，supervisor 把它当数据读取：

```sh
#!/bin/sh
# supervisor:Type=respawn
# supervisor:Start=20
# supervisor:Stop=20

case "$1" in
initial) mkdir -p /var/lib/foo || exit 1 ;;
start)   exec /usr/java/usr/sbin/foo --foreground ;;
stop)    [ "${SUPERVISOR_PID:-0}" -gt 1 ] && kill -TERM "$SUPERVISOR_PID" ;;
esac
exit 0
```

要点：脚本必须可执行并且 Shebang 是设备上的绝对路径；`start` 必须保持前台；不认识的动作必须忽略并 `exit 0`；`Start`/`Stop` 是 `0`~`99` 的排序号，已用的有 10 openssh-server、20 smartdns、30 mosquitto、40 clash、50 zerotier。完整的配置项、动作语义、环境变量和范例见 [supervisor/README.md](supervisor/README.md)。一个模块可以带多个服务脚本，也可以一个都没有（如 `zlib`、`openssl`）。

### 4.4 依赖模块与运行时找库（`$ORIGIN` rpath）

`zlib` 和 `openssl` 只是普通模块，没有特殊的构建逻辑；它们被别的模块通过 `MOD_DEPENDS` 引用，自己不带服务脚本。任何模块都可以通过 `$$BUILD_DIR/<模块>/install`（`$$BUILD_DIR` 是 `build/<MODE>`，由顶层 Makefile 导出）引用依赖的 staged 安装树，构建时拿它的头文件和库，例子见 `smartdns/config.mak` 和 `openssh-server/config.mak`。

**运行时**，依赖方的二进制通过 `$ORIGIN` 相对的 `-Wl,-rpath,...`（如 `-Wl,-rpath,'$$ORIGIN/../../openssl/lib'`）找到同伴模块的共享库，由动态链接器相对二进制自己在设备上的目录解析。这并不是必须的（挂载点是固定的），但能让每个模块的 rpath 自成一体，不用写一个跨两个模块的绝对路径。

**`config.mak` 里的 `$ORIGIN` 为什么需要这么多 `$`：** 让字面的 `$ORIGIN`（保留那个 `$`）原样到达最终链接出来的二进制的 RUNPATH，所需的转义取决于这个模块的 `config.mak` 和实际链接命令之间还隔着多少层文本处理，这随模块而异，取决于上游自己的构建系统：

- `smartdns/config.mak`：`LDFLAGS=...` 写在 `make` 自己的命令行上（`make -C ... LDFLAGS="..."`）。**GNU Make 对命令行变量赋值的处理会多做一遍 `$` 折叠**，比普通 Makefile 配方的单次折叠多一遍。需要带引号的四个 `$` 的写法；
- `openssh-server/config.mak`：`LDFLAGS=...` 作为环境变量交给 autoconf 生成的 `./configure`，它把值嵌进它写出的 Makefile（又多一遍 `make` 读取）。同样是四个 `$`。OpenSSH 的 `configure` 还会根据 `--with-ssl-dir=`/`--with-zlib=` 自动加上它自己的 `-R/-rpath`，这会把**构建主机**的绝对路径嵌进二进制，除非传 `--without-rpath`，本模块传了。

新模块需要同伴模块的 rpath 时，不要假定现有模块的转义可以直接照搬：重新干净构建后，用 `readelf -d <二进制> | grep RUNPATH`（或 `strings <二进制> | grep ORIGIN`）实际验证。验证前要清掉该模块的 `build/` **和** `dl/<模块>`，因为一个已经构建好的旧对象文件或二进制，可能因为跳过重新链接而掩盖错误的 `LDFLAGS`。

### 4.5 新增模块清单

1. 建 `<模块>/config.mak`（`SRC_URL`，必要时 `MOD_*` 和 `MOD_DEPENDS`）；
2. 需要补丁就放 `patches/*.patch`；需要随镜像带配置或服务脚本，放 `rootfs/`（路径相对设备的 `/usr/java`）；
3. 在 `config_default` 加 `CONFIG_<模块>=y`，`make default`；
4. `make <模块>` 单独构建，`make` 构建全部并打包出镜像；
5. 检查 `output/rootfs/` 里的文件位置、服务脚本的可执行位，必要时 `readelf -d` 检查 RUNPATH。

## 5. 现有模块

| 模块 | 说明 | 依赖 | 服务（Start） |
|---|---|---|---|
| `supervisor` | 服务管理器和 `systemctl` 客户端 | | |
| `wrapper` | setuid-root 的 `/bin/java` | supervisor | |
| `zlib` | 压缩库 | | |
| `openssl` | TLS/加密库 | | |
| `openssh-server` | OpenSSH 服务端 | zlib、openssl | `openssh-server`（10） |
| `smartdns` | DNS 转发器 | openssl | `smartdns`（20） |
| `mosquitto` | MQTT broker | | `mosquitto`（30） |
| `clash` | clash/mihomo 代理（预编译二进制） | | `clash`（40） |
| `zerotier` | ZeroTier（默认关闭） | | `zerotier`（50） |

**zerotier 的 home 目录。** ZeroTier 的配置（身份、authtoken、`local.conf` 等）保存在 home 目录中，它的选择顺序是：

1. 服务启动时的 `-U`。服务脚本用 `zerotier-one -U "$ROOT_DIR/etc/zerotier"`，目录在运行时由 `ROOT_DIR` 决定。
2. CLI 的 `-D<目录>`，或环境变量 `ZEROTIER_HOME`。
3. 编译时的默认值：`$(ROOT_PREFIX)/etc/zerotier`，即 `/usr/java/etc/zerotier`（`zerotier/config.mak` 设置 `ZT_HOME_DEFAULT`，补丁 `zerotier/patches/0004-*` 把它编译进程序）。

因此 `zerotier-cli info` 不加参数就能在设备上使用。要使用其他目录时，用 `-D` 或设置 `ZEROTIER_HOME`。

**smartdns 与 53 端口重定向。** smartdns 的服务脚本用 iptables（`nat PREROUTING`）把 LAN 的 53 端口重定向到 smartdns 自己监听的 8053，让客户端绕不开它。规则属于一次 `start`：`start` 装规则然后 `exec` smartdns，装规则出错就直接退出（没有重定向就不运行 smartdns，只有 IPv6 是可选的）；supervisor 在每次 `start` 退出后都执行 `cleanup`，删掉规则。所以崩溃、`systemctl stop`、反复崩溃被限流（`rate-limited`），都不会留下重定向。规则在 smartdns 开始监听之前就装好，所以启动期间 LAN 的 DNS 查询会失败。`systemctl reload smartdns` 重新装规则（厂商防火墙刷掉 nat 表之后用）。LAN 接口（默认 `br0`，**没有在设备上验证过**：接口不存在时 smartdns 不会启动）、端口和协议（默认只有 UDP，与 `smartdns.conf` 里的 `bind` 对应）可以在 `/userconfig/etc/smartdns/override.env` 里改（设备上即 `/usr/java/etc/smartdns/override.env`），见脚本头部的注释。测试：先 `make -C supervisor`，再 `smartdns/test.sh`，它使用假的 `iptables` 和假的 smartdns。

## 6. 文档索引与许可

- [wrapper/README.md](wrapper/README.md)：`/bin/java` 包装程序，启动流程、环境、`rcS` 规则、安全；
- [supervisor/README.md](supervisor/README.md)：服务管理器，目录布局、服务脚本格式、生命周期、`systemctl`；
- 设备启动流程的分析：`ZXHN_F7005MV3/启动流程分析.md`（本仓库之外）。

许可证：GPLv2，见 [`LICENSE`](LICENSE)。
