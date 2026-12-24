# 114 GiB 启动候选版

仅用于离线模拟。以本地 v76 源码为输入，运行以下命令。

```sh
python3 -B scripts/release/test_114g_guard.py --source-root "$V76"
python3 -B scripts/release/test_114g_guard.py --source-root "$V76" --cc gcc
```

脚本将[候选代码](scripts/release/hfs_guard_114g.c)和历史 init 组合到临时目录，只执行[模拟测试](scripts/release/hfs_guard_mock.c)。只接受占满 100 GiB 数据分区的 HFSX 卷，较小的合法卷也会被拒绝。挂载失败时 PID 1 等待恢复，设备可能无法启动。禁止直接部署。详见[存储审查](docs/community/STORAGE.md)。
