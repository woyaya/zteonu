# wrapper

镜像里的 `/usr/java/bin/java`：一个 setuid-root 的 ELF，是设备启动固件时 `osgid` 执行的入口。它把 root 权限接下来，准备好环境，运行一次启动脚本 `rcS`，然后 `exec` [supervisor](../supervisor/README.md)。源码是单个 `wrapper.c`。

## 1. 为什么需要它

原厂固件里，`osgid`（root）fork 出子进程，`setuid(58327)` 永久降权为 `osgi` 用户，再 `execve("/usr/java/bin/java", "-Djava.security.policy=... -jar /usr/java/bin/felix.jar" ...)` 启动 OSGi/Felix 容器。

本项目的镜像不带 JVM，而是在 `/usr/java/bin/java` 放这个 wrapper：

- 文件是 root 所有且设了 setuid 位（模式 `4755`），内核在 `execve` 时把进程的有效 uid 重新提升为 `0`，尽管调用者 `osgid` 已经降权为 `osgi`（已在目标设备上验证）；
- `osgid` 看到的仍是它期望的 `java` 进程，可以继续监视它；wrapper `exec` supervisor 后沿用同一个 PID；
- 原来传给 JVM 的那一长串参数全部被忽略。

wrapper **必须是真正的 ELF**，不能是脚本：Linux 内核出于安全考虑，会忽略脚本文件上的 setuid 位。

## 2. 启动流程

```text
osgid ──fork, setuid(osgi)──▶ execve /usr/java/bin/java      （有效 uid 变为 0）
                                  │
                                  ├─ 1. 检查有效 uid 为 0，然后 setgid(0)/setuid(0) 变成完整的 root
                                  ├─ 2. 确定 ROOT_DIR 和 CONFIG_DIR
                                  ├─ 3. 清空环境，只设置 PATH、ROOT_DIR、CONFIG_DIR
                                  ├─ 4. 运行 rcS（按 §2.4 的顺序查找），等它结束（每次开机一次）
                                  └─ 5. execve <ROOT_DIR>/sbin/supervisor --root R
                                         （同一个 PID，从此由 supervisor 管理服务）
```

### 2.1 完整的 root

`osgid` 启动 wrapper 时，setuid 位只把**有效** uid 变成 `0`，**真实** uid 仍是 `osgi`。有些程序，包括 dash 和 bash 这样的 shell，在两者不同时会主动放弃 root、退回真实 uid，这样 `rcS` 和所有服务都会悄悄失去 root 权限。所以 wrapper 先执行 `setgid(0)` 和 `setuid(0)`。如果内核不允许（需要 `CAP_SETUID`），wrapper 记录 `warning: not fully root: uid=...` 并照常继续，设备上排查权限问题时先看日志里有没有这一行。

### 2.2 目录布局

只有一个目录变量 `ROOT_DIR`，它是镜像的挂载点，其余都在它下面：

| 路径 | 内容 |
|---|---|
| `<ROOT_DIR>/etc_ro/` | 镜像自带的 `/etc` 内容，只读：`rcS`、服务脚本（`init.d/`）、默认配置、firstboot 脚本。只有 `rcS` 在设置 `etc` 时读取它，设备上的其他程序都不用这个目录 |
| `<ROOT_DIR>/etc/` | 可写的合并视图，supervisor 从这里读服务脚本（`init.d/`）和启用链接（`rc.d/`）。镜像里它只是一个空的挂载点；`rcS` 在上面依次挂 overlayfs、bind、tmpfs |
| `<CONFIG_DIR>/etc/` | overlay 的 upper 层，所有改动都在这里；bind 时它就是挂载源 |
| `CONFIG_DIR` | 可写配置的持久存储，默认 `/userconfig`（见下面的 CONFIG_DIR 解析） |

`ROOT_DIR` 从 `/proc/self/exe` 推导：内核执行的文件是 `<root>/bin/java`，则 `ROOT_DIR=<root>`。推导不出来（文件不是 `<root>/bin/java`）则用内置默认值 `/usr/java`，它在源码里是 `ROOT_DIR`，构建时由 `config.mak` 里的 `WRAPPER_ROOT_DIR` 通过 `-DROOT_DIR` 替换。

**`ROOT_DIR` 不读取 argv 和环境。** `/proc/self/exe` 是内核在 `execve` 时设置的，进程自己改不了，argv 和环境也影响不了它，它指向的就是携带 setuid 权限的那个文件。所以 `ROOT_DIR` 指向的一定是拥有这份权限的镜像，而不是调用者指定的某个目录。

### CONFIG_DIR 的解析

优先级从高到低：

1. 命令行：argv 里的 `--config-dir DIR` 或 `--config-dir=DIR`；
2. 环境变量 `CONFIG_DIR`；
3. 编译时常量 `-DCONFIG_DIR`（`config.mak` 里的 `WRAPPER_CONFIG_DIR`，默认 `/userconfig`）；
4. 默认值 `/userconfig`。

前两项只对**真实 uid 为 0** 的调用者生效。osgid 以 osgi 用户（真实 uid 58327）启动 wrapper，所以它传来的 argv 和环境里的 `CONFIG_DIR` 被忽略。原因是 rcS 以 root 运行，并在 `CONFIG_DIR` 下建目录、挂载、`rm -rf`；如果普通用户能指定这个目录，就能让 root 写和删任意位置。root 调用者本来就能做任何事，所以允许。真实 uid 在 `become_root()` 之前读取。值必须是绝对路径，且不能含 `..`，否则 wrapper 报 FATAL 并退出。

### 2.3 环境

wrapper 先清空调用者传来的整个环境（它可能带有 `LD_*`、`PATH` 等，而之后启动的一切都以 root 运行），然后只设置三个变量：

```text
PATH=/usr/sbin:/usr/bin:/sbin:/bin:<root>/bin:<root>/sbin:<root>/usr/bin:<root>/usr/sbin
ROOT_DIR=<root>
CONFIG_DIR=<config>
```

`CONFIG_DIR` 在清空之前读取，见下面的「CONFIG_DIR 的解析」。

`PATH` 是固定的：系统目录在前，镜像自己的目录追加在后。此后启动的每个进程都继承它们，包括服务的子孙进程。

### 2.4 `rcS`

`rcS`（源码是顶层 `rootfs/etc/rcS`，镜像里是 `etc_ro/rcS`）在 supervisor 之前运行，用于准备服务所依赖的环境。rcS 运行时 `<ROOT_DIR>/etc` 还是空的挂载点，所以 wrapper 只在两处找它，用第一个存在的普通文件：

1. `<CONFIG_DIR>/etc/rcS`：这里有一份 rcS 说明它被改过或已经拷过：
   - overlay 的 upper 层。overlayfs 只在写入时才把文件复制上来，所以这里的 rcS 是用户改过的；
   - bind 退路拷贝的一份。拷贝只在 `.ready` 不存在时做，之后不再更新，所以镜像升级后这份旧的 rcS 仍会被优先运行。tmpfs 退路的拷贝不落盘，不会出现在这里；
2. `<ROOT_DIR>/etc_ro/rcS`：镜像自带的脚本，用于第一次运行和 overlay 下未修改的 rcS，以及不支持 overlayfs 的系统。

两处都没有时记录日志并跳过 rcS，supervisor 照常启动。

rcS 自己依次做这些事（只有第 1 步会用到 `etc_ro`）：

1. **建立 `<ROOT_DIR>/etc` 的可写视图**（`setup_etc`，最先做）。overlay 和 bind 挂载后要通过写入测试（`writable_ok`）才算可用。测试只在标记文件 `.rw-ok` 不存在时做一次：创建、读回、删除另一个文件 `.rw-probe`，成功后创建 `.rw-ok`。标记和数据在同一个持久存储里，以后的挂载看到它就直接认为可写；tmpfs 不测试：
   - 先尝试 overlayfs：lowerdir 是 `<ROOT_DIR>/etc_ro`（镜像，只读），upperdir 是 `$CONFIG_DIR/etc`，workdir 是 `$CONFIG_DIR/work`（每次开机前清空），挂载在 `<ROOT_DIR>/etc` 上。挂载成功但不可写则卸载，进入下一步；
   - 退回 bind：把 `$CONFIG_DIR/etc` bind 到 `<ROOT_DIR>/etc`。bind 失败或不可写则卸载，进入下一步；
   - 最后退回 tmpfs：在 `<ROOT_DIR>/etc` 上挂一个 8 MB 的 tmpfs。服务以镜像的默认值起来，但用户的修改在重启后丢失；
   - bind 和 tmpfs 之后的动作相同：如果不存在 `<ROOT_DIR>/etc/.ready`，就把 `etc_ro` 的内容拷进去，再创建 `.ready`，然后 `sync`。tmpfs 上 `.ready` 每次开机都会丢失，所以每次开机都会重新拷贝；
   - 三种都失败只记录日志，`<ROOT_DIR>/etc` 保持为空。supervisor 从 `etc/init.d` 读服务脚本，所以此时找不到任何服务，服务不会启动；
   - 之后 firstboot 脚本从 `<ROOT_DIR>/etc/firstboot` 读取，它在各种模式下都可见（overlay 来自 lower 层，bind 或 tmpfs 是拷贝来的）。
2. 在 filter 的 INPUT、FORWARD 和 nat 的 PREROUTING 上建立用户链 `UsrInput`、`UsrForward`、`UsrRouting`，并各挂一条跳转规则，供服务（openssh-server、zerotier）往里加规则。重复运行不会产生重复的跳转。

`rcS` 不启动任何服务，服务由 supervisor 按 `<ROOT_DIR>/etc/rc.d` 里的启用链接管理（见 [supervisor/README.md](../supervisor/README.md) §3）。


规则（均由 wrapper 保证）：

- **每次开机一次。** 标记文件 `/var/run/zteonu-rcS.done`（`/var` 是 tmpfs，重启即清空）记录它已经运行过，所以重启后会再次运行，但 `osgid` 只是重启 wrapper 时不会。标记路径可用 `-DRCS_DONE_MARKER='"..."'` 改；
- **同步阻塞。** 它运行完之前，什么服务都不会启动，所以不能长时间等待。需要后台运行的东西请放进后台，或者做成服务；
- **直接执行**，所以需要 Shebang 和可执行位。存在但不可执行的文件被跳过并记录日志；
- **可选。** `rcS` 不存在只记录日志，继续启动；
- **失败不阻止服务启动。** 失败（退出码非零，或 Shebang 无法执行）只记录日志。这是有意的：设备启动后没有 ssh 可以登录，比 `rcS` 只执行了一半更难修。想改成失败就中止的话，让 `run_rcs_once()` 返回失败，并在 `main()` 里据此返回；
- `rcS` 在 supervisor 扫描服务**之前**运行，因此它创建的启用链接在 supervisor 启动时就会被识别；
- `rootfs/` 下的文本文件里的 `@KEY@` 占位符在构建镜像时被替换（见顶层 README 的 `config.env`），`rcS` 也可以用 `@KEY@`。

### 2.5 日志

wrapper 的日志写到 stderr，前缀 `[java-wrapper]`。`osgid` 通常把它接到设备的 shellproxy 日志流上，可以从设备端的日志收集器看到。启动时会记录两行：`ROOT_DIR=... (from /proc/self/exe)` 和 `CONFIG_DIR=... (<来源>)`。

## 3. 构建

`config.mak` 是顶层 Makefile 引入的模块片段，源码在目录里（`SRC_URL = wrapper.c` 是相对路径，按 `file` 类型处理）：

| 变量 | 默认值 | 含义 |
|---|---|---|
| `WRAPPER_ROOT_DIR` | `/usr/java` | `ROOT_DIR` 的内置默认值，推导不出时使用 |
| `WRAPPER_CONFIG_DIR` | `/userconfig` | `CONFIG_DIR` 的编译时常量（`-DCONFIG_DIR`） |

- 用交叉工具链编译成动态链接的 ELF（与镜像里的其他二进制一样，使用设备自带的 libc）；
- 安装为 `bin/java`。**模式 `4755` 和 root 所有者不在这里设置**，而是在顶层 `make rootfs`（默认的 `make` 包含它）组装 rootfs 时统一设置（构建主机不是 root，不能 `chown`；`mksquashfs -all-root` 保证镜像里的所有者是 root）；
- `MOD_DEPENDS = supervisor`：wrapper 自己的编译不需要 supervisor，声明依赖是为了让 supervisor 先装进 staging 树。

```sh
make wrapper        # 只构建它和依赖的 supervisor
make                # 整个镜像；组装 rootfs 时设置 /bin/java 为 4755
```

仓库里没有 wrapper 的自动化测试。验证方式：构建后在设备上（或把镜像挂载到 `/usr/java` 后）检查日志里的 `[java-wrapper]` 行，确认 `ROOT_DIR` 和没有 `not fully root` 警告。

## 4. 安全

wrapper 以 root 运行，设计要点：

- 忽略调用者的 argv 和环境，调用者不能选择 root 要执行代码的目录；
- `ROOT_DIR` 来自 `/proc/self/exe`，调用者无法伪造；
- root 使用的 `PATH` 是固定的，调用者不能让 `rcS` 去运行它自己的命令；
- 不控制：文件描述符、信号掩码和 umask 仍从调用者（`osgid`）继承；
- 镜像自己的 `rcS` 和服务脚本按设计就以 root 运行。

把 wrapper 复制到别处不会得到 root（setuid 位在复制时丢失）；非所有者用户在别处给它建硬链接，会被内核的 `protected_hardlinks` 阻止。

修改 `wrapper.c` 时请保持：不读 argv 和环境、`ROOT_DIR` 只从 `/proc/self/exe` 取、环境一律重建。
