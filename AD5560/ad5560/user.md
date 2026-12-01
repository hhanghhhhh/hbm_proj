## AD5560

### 代码待做

紧急下电不能走 ramp，所以下电斜率也没必要了。

上位机打印日志格式可以参考如下，或者说给上位机提供的指令列表（点表）格式：
``` text
// 1. 配置所有 Device
WRITE BUS0 DEV0  0x08 = 0x1C19  // FIN DAC = 0V
WRITE BUS0 DEV0  0x3E = xxxx    // Ramp End
WRITE BUS0 DEV0  0x3F = xxxx    // Ramp Step
WRITE BUS0 DEV0  0x40 = xxxx    // RCLK Div
...
WRITE BUS7 DEV15 0x40 = xxxx

BARRIER                         // 所有配置完成

// 2. 第一组上电
WRITE BUS0 DEV0  0x41 = 0xFFFF
...
WRITE BUS2 DEV1 0x41 = 0xFFFF

DELAY 10ms

// 3. 第二组上电
WRITE BUS2 DEV3  0x41 = 0xFFFF
...
WRITE BUS3 DEV1 0x41 = 0xFFFF

DELAY 10ms
```

上位机的每条指令最好都有对应的状态可以查询，获取执行到哪一步、是否执行完成、执行结果。

AD5560 的通信频率目前 1M，后续要改为 10M，试试看 16 路是否 ok。

branch 2 功能应该是通过继电器实现的，提前切好。
branch 2 的功能要考虑。通过 config 提供，还是通过什么提供，提前切好继电器？

数字示波器功能、静态 DC 测试功能

默认的初始化配置要做在子板上，上电后给所有外设进行一次初始化配置。

### 新版本设计

每个板卡 44 路 AD5560，使用 8 通道采样 ADC SGM51652S8，500k 采样率。

每个机箱 10 块板卡。

继电器切换序列是否要支持上位机写入？

支持预载。

每个 AD5560 上不需要 DDR 吧，总的控制板搞个 DDR 就行了，aurora 传输一些寄存器，没几个数据，应该很快的。












### 硬件需求

是否要来一个主板卡识别？把程序放主板卡？主板卡总控。

内存条？ 控制板？

对上位机是一个电源通道，还是一组电源？


### 对上位机接口、命令

查询是否配置过，要不然板卡断电重启了？


