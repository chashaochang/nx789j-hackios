/* SPDX-License-Identifier: MIT */
/*
 * nx789j_ir.c -- SM8750 (NX789J RedMagic 10 Pro) PWM-over-SPI IR Blaster Kernel Driver.
 *
 * Strictly standby at boot: ZERO GCC/TLMM/QUP2 hardware writes during nx789j_ir_init(),
 * ZERO background threads, ZERO ml_io_unmap(), pure integer math (FP_ARITH=0 / UDIVTI3=0).
 */
#include <sys/nx789j_ir.h>

#ifdef KERNEL
#include <kern/clock.h>
#include <kern/kalloc.h>
#include <kern/locks.h>
#include <kern/sched_prim.h>
#include <libkern/libkern.h>
#include <mach/mach_types.h>
#include <miscfs/devfs/devfs.h>
#include <sys/conf.h>
#include <sys/errno.h>
#include <sys/ioccom.h>
#include <sys/param.h>
#include <sys/sysctl.h>
#include <sys/systm.h>
#include <sys/uio.h>

extern vm_offset_t ml_io_map(vm_offset_t phys_addr, vm_size_t size);

/* Verified SM8750 physical addresses (Android _b DT + mainline gcc-sm8750.c / pinctrl-sm8750.c) */
#define IR_GCC_PHYS             0x00100000UL
#define IR_GCC_SIZE             0x60000UL
#define IR_TLMM_PHYS            0x0f100000UL
#define IR_TLMM_SIZE            0x102000UL
#define IR_SE_PHYS              0x00888000UL    /* QUP2 SE2: spi@888000 (irled@0) */
#define IR_SE_SIZE              0x4000UL

/* GCC Wrap2 vote + S2 clocks (gcc-sm8750.c lines 897, 2250, 2339, 2507, 2522) */
#define IR_GCC_VOTE             (ir_gcc + 0x52010UL)
#define IR_VOTE_QUP2_CORE       (1u << 0)
#define IR_VOTE_QUP2_S_AHB      (1u << 1)
#define IR_VOTE_QUP2_M_AHB      (1u << 2)
#define IR_VOTE_QUP2_CORE_2X    (1u << 3)
#define IR_VOTE_QUP2_S2         (1u << 6)
#define IR_GCC_QUP2_M_AHB_CBCR  (ir_gcc + 0x23298UL)
#define IR_GCC_QUP2_S_AHB_CBCR  (ir_gcc + 0x2329cUL)
#define IR_GCC_QUP2_CORE_CBCR   (ir_gcc + 0x232a0UL)
#define IR_GCC_QUP2_S2_CBCR     (ir_gcc + 0x1e27cUL)
#define IR_GCC_QUP2_S2_CMD      (ir_gcc + 0x1e28cUL)
#define IR_GCC_QUP2_S2_CFG      (ir_gcc + 0x1e290UL)
#define IR_GCC_QUP2_S2_DFSR     (ir_gcc + 0x1e2a0UL)
#define IR_GCC_QUP2_S2_PCFG(l)  (ir_gcc + 0x1e2a8UL + 4UL * (l))
#define IR_GCC_QUP2_S2_PM(l)    (ir_gcc + 0x1e2e8UL + 4UL * (l))
#define IR_GCC_QUP2_S2_PN(l)    (ir_gcc + 0x1e328UL + 4UL * (l))
#define IR_CLK_OFF              (1u << 31)
#define IR_XO_HZ                19200000u

/* TLMM GPIO 9 (MOSI = qup2_se2_l1, func 1, 6 mA, bias-disable) */
#define IR_MOSI_PIN             9u
#define IR_GPIO_CFG(n)          (ir_tlmm + 0x1000UL * (n))
#define IR_GPIO_IO(n)           (ir_tlmm + 0x1000UL * (n) + 4UL)
#define IR_CFG_OE               (1u << 9)
#define IR_CFG_EGPIO_PRESENT    (1u << 11)
#define IR_CFG_EGPIO_ENABLE     (1u << 12)
#define IR_PIN_FUNC_SPI         1u

/* GENI SE SPI FIFO registers (identical to working hakios_nx789j_touch.c) */
#define GENI_FORCE_DEFAULT      (ir_se + 0x020UL)
#define GENI_OUTPUT_CTRL        (ir_se + 0x024UL)
#define GENI_CGC_CTRL           (ir_se + 0x028UL)
#define GENI_STATUS             (ir_se + 0x040UL)
#define GENI_SER_M_CLK_CFG      (ir_se + 0x048UL)
#define GENI_IF_DISABLE_RO      (ir_se + 0x064UL)
#define GENI_FW_REVISION_RO     (ir_se + 0x068UL)
#define GENI_CLK_SEL            (ir_se + 0x07cUL)
#define SPI_CPHA                (ir_se + 0x224UL)
#define SPI_LOOPBACK            (ir_se + 0x22cUL)
#define SPI_CPOL                (ir_se + 0x230UL)
#define SPI_DEMUX_OUTPUT_INV    (ir_se + 0x24cUL)
#define SPI_DEMUX_SEL           (ir_se + 0x250UL)
#define GENI_BYTE_GRAN          (ir_se + 0x254UL)
#define GENI_DMA_MODE_EN        (ir_se + 0x258UL)
#define SPI_TRANS_CFG           (ir_se + 0x25cUL)
#define GENI_TX_PACKING_CFG0    (ir_se + 0x260UL)
#define GENI_TX_PACKING_CFG1    (ir_se + 0x264UL)
#define SPI_WORD_LEN            (ir_se + 0x268UL)
#define SPI_TX_TRANS_LEN        (ir_se + 0x26cUL)
#define SPI_RX_TRANS_LEN        (ir_se + 0x270UL)
#define SPI_DELAY_COUNTERS      (ir_se + 0x278UL)
#define GENI_M_CMD0             (ir_se + 0x600UL)
#define GENI_M_CMD_CTRL         (ir_se + 0x604UL)
#define GENI_M_IRQ_STATUS       (ir_se + 0x610UL)
#define GENI_M_IRQ_EN           (ir_se + 0x614UL)
#define GENI_M_IRQ_CLEAR        (ir_se + 0x618UL)
#define GENI_S_IRQ_CLEAR        (ir_se + 0x648UL)
#define GENI_TX_FIFO            (ir_se + 0x700UL)
#define GENI_TX_FIFO_STATUS     (ir_se + 0x800UL)
#define GENI_RX_FIFO_STATUS     (ir_se + 0x804UL)
#define GENI_TX_WATERMARK       (ir_se + 0x80cUL)
#define SE_DMA_TX_IRQ_CLR       (ir_se + 0xc44UL)
#define SE_DMA_RX_IRQ_CLR       (ir_se + 0xd44UL)
#define SE_GSI_EVENT_EN         (ir_se + 0xe18UL)
#define SE_IRQ_EN               (ir_se + 0xe1cUL)
#define SE_HW_PARAM_0           (ir_se + 0xe24UL)
#define SE_DMA_GENERAL_CFG      (ir_se + 0xe30UL)

#define M_CMD_DONE              (1u << 0)
#define M_CMD_CANCEL            (1u << 4)
#define M_CMD_ABORT             (1u << 5)
#define M_ERRORS                ((1u << 1) | (1u << 2) | (1u << 3) | (1u << 24) | (1u << 25) | (1u << 28) | (1u << 29))
#define SPI_TX_ONLY             (1u << 27)

static lck_grp_t *ir_lck_grp;
static lck_mtx_t ir_lock;
static bool ir_dev_ready;
static bool ir_hw_inited;
static bool ir_broken;
static bool ir_quiesced;
static vm_offset_t ir_gcc;
static vm_offset_t ir_tlmm;
static vm_offset_t ir_se;
static uint32_t ir_src_hz;
static uint32_t ir_clk_sel;
static uint32_t ir_fifo_depth;
static uint32_t ir_fw_proto;
static uint32_t ir_last_carrier_hz = NX789J_IR_CARRIER_DEFAULT_HZ;
static uint32_t ir_last_spi_hz;
static uint32_t ir_last_bytes;
static uint32_t ir_tx_ok;
static uint32_t ir_tx_err;
static int ir_last_err;
static char ir_err_msg[64] = "standby";
static uint8_t ir_tx_buf[NX789J_IR_MAX_BYTES];

static inline uint32_t
ir_rd(vm_offset_t addr)
{
	return *(volatile uint32_t *)addr;
}

static inline void
ir_wr(vm_offset_t addr, uint32_t val)
{
	*(volatile uint32_t *)addr = val;
	__builtin_arm_dsb(0xf);
}

static void
ir_sleep_us(uint32_t us)
{
	delay_for_interval(us, NSEC_PER_USEC);
}

static void
ir_mosi_set_spi(void)
{
	uint32_t orig = ir_rd(IR_GPIO_CFG(IR_MOSI_PIN));
	uint32_t cfg = (IR_PIN_FUNC_SPI << 2) | (2u << 6); /* 6 mA, bias-disable */
	if ((orig & IR_CFG_EGPIO_PRESENT) != 0u) {
		cfg |= (IR_CFG_EGPIO_PRESENT | IR_CFG_EGPIO_ENABLE);
	}
	ir_wr(IR_GPIO_CFG(IR_MOSI_PIN), cfg);
}

static void
ir_mosi_set_idle_low(void)
{
	uint32_t orig = ir_rd(IR_GPIO_CFG(IR_MOSI_PIN));
	uint32_t cfg = (1u << 6) | IR_CFG_OE; /* func=0 GPIO, 4 mA, output, bias-disable */
	if ((orig & IR_CFG_EGPIO_PRESENT) != 0u) {
		cfg |= (IR_CFG_EGPIO_PRESENT | IR_CFG_EGPIO_ENABLE);
	}
	ir_wr(IR_GPIO_IO(IR_MOSI_PIN), 0u);
	ir_wr(IR_GPIO_CFG(IR_MOSI_PIN), cfg);
}

static uint32_t
ir_rcg_rate(uint32_t cfg, uint32_t m, uint32_t not_n_minus_m)
{
	static const uint32_t parent[8] = { IR_XO_HZ, 600000000u, 0u, 0u, 0u, 0u, 300000000u, 0u };
	uint64_t hz = parent[(cfg >> 8) & 7u];
	uint32_t div = cfg & 0x1fu;
	uint32_t mode = (cfg >> 12) & 3u;
	if (div != 0u) {
		hz = (hz * 2ULL) / (uint64_t)(div + 1u);
	}
	if (mode != 0u) {
		uint32_t n = (~not_n_minus_m & 0xffffu) + (m & 0xffffu);
		if (n != 0u) {
			hz = (hz * (uint64_t)(m & 0xffffu)) / (uint64_t)n;
		}
	}
	return (uint32_t)hz;
}

static bool
ir_hw_bringup_locked(void)
{
	if (ir_hw_inited) {
		return !ir_broken;
	}
	if (ir_gcc == 0) ir_gcc = ml_io_map(IR_GCC_PHYS, IR_GCC_SIZE);
	if (ir_tlmm == 0) ir_tlmm = ml_io_map(IR_TLMM_PHYS, IR_TLMM_SIZE);
	if (ir_se == 0) ir_se = ml_io_map(IR_SE_PHYS, IR_SE_SIZE);
	if (ir_gcc == 0 || ir_tlmm == 0 || ir_se == 0) {
		strlcpy(ir_err_msg, "io_map_fail", sizeof(ir_err_msg));
		ir_broken = true;
		return false;
	}

	ir_wr(IR_GCC_VOTE, ir_rd(IR_GCC_VOTE) | IR_VOTE_QUP2_CORE | IR_VOTE_QUP2_CORE_2X |
	    IR_VOTE_QUP2_M_AHB | IR_VOTE_QUP2_S_AHB);
	if ((ir_rd(IR_GCC_QUP2_S2_DFSR) & 1u) != 0u) {
		ir_src_hz = 0u;
		for (uint32_t lvl = 0u; lvl < 8u; lvl++) {
			uint32_t hz = ir_rcg_rate(ir_rd(IR_GCC_QUP2_S2_PCFG(lvl)),
			    ir_rd(IR_GCC_QUP2_S2_PM(lvl)), ir_rd(IR_GCC_QUP2_S2_PN(lvl)));
			if (hz >= 4000000u && (ir_src_hz == 0u || hz < ir_src_hz)) {
				ir_src_hz = hz;
				ir_clk_sel = lvl;
			}
		}
		if (ir_src_hz == 0u) {
			ir_src_hz = IR_XO_HZ;
			ir_clk_sel = 0u;
		}
	} else {
		ir_wr(IR_GCC_QUP2_S2_CFG, (ir_rd(IR_GCC_QUP2_S2_CFG) & ~0x371fu) | 1u);
		ir_wr(IR_GCC_QUP2_S2_CMD, ir_rd(IR_GCC_QUP2_S2_CMD) | 1u);
		for (int i = 0; i < 500 && (ir_rd(IR_GCC_QUP2_S2_CMD) & 1u); i++) {
			ir_sleep_us(10u);
		}
		ir_src_hz = IR_XO_HZ;
		ir_clk_sel = 0u;
	}
	ir_wr(IR_GCC_VOTE, ir_rd(IR_GCC_VOTE) | IR_VOTE_QUP2_S2);
	bool clk_ok = false;
	for (int i = 0; i < 1000; i++) {
		if (((ir_rd(IR_GCC_QUP2_M_AHB_CBCR) | ir_rd(IR_GCC_QUP2_S_AHB_CBCR) |
		      ir_rd(IR_GCC_QUP2_CORE_CBCR) | ir_rd(IR_GCC_QUP2_S2_CBCR)) & IR_CLK_OFF) == 0u) {
			clk_ok = true;
			break;
		}
		ir_sleep_us(10u);
	}
	if (!clk_ok) {
		strlcpy(ir_err_msg, "clk_timeout", sizeof(ir_err_msg));
		ir_broken = true;
		return false;
	}

	uint32_t fw = ir_rd(GENI_FW_REVISION_RO);
	ir_fw_proto = (fw >> 8) & 0xffu;
	if (ir_fw_proto != 1u) {
		snprintf(ir_err_msg, sizeof(ir_err_msg), "bad_proto_%u", ir_fw_proto);
		ir_broken = true;
		return false;
	}
	if ((ir_rd(GENI_IF_DISABLE_RO) & 1u) != 0u) {
		strlcpy(ir_err_msg, "fifo_disabled", sizeof(ir_err_msg));
		ir_broken = true;
		return false;
	}
	uint32_t hw0 = ir_rd(SE_HW_PARAM_0);
	ir_fifo_depth = (hw0 >> 16) & 0xffu;
	if (ir_fifo_depth < 4u) {
		snprintf(ir_err_msg, sizeof(ir_err_msg), "bad_fifo_%#x", hw0);
		ir_broken = true;
		return false;
	}

	ir_wr(SE_GSI_EVENT_EN, 0u);
	ir_wr(GENI_M_IRQ_CLEAR, 0xffffffffu);
	ir_wr(GENI_S_IRQ_CLEAR, 0xffffffffu);
	ir_wr(SE_DMA_TX_IRQ_CLR, 0xffffffffu);
	ir_wr(SE_DMA_RX_IRQ_CLR, 0xffffffffu);
	ir_wr(GENI_CGC_CTRL, ir_rd(GENI_CGC_CTRL) | 0x7fu);
	ir_wr(SE_DMA_GENERAL_CFG, ir_rd(SE_DMA_GENERAL_CFG) | 0xfu);
	ir_wr(GENI_OUTPUT_CTRL, 0x7fu);
	ir_wr(GENI_FORCE_DEFAULT, 1u);
	ir_wr(GENI_DMA_MODE_EN, ir_rd(GENI_DMA_MODE_EN) & ~1u);
	ir_wr(GENI_TX_WATERMARK, 0u);
	ir_wr(SE_IRQ_EN, ir_rd(SE_IRQ_EN) | 0xfu);
	ir_wr(GENI_M_IRQ_EN, ir_rd(GENI_M_IRQ_EN) | 0x7fc0007fu);

	/* SPI Mode 0, 8-bit MSB first, 4 bytes per FIFO word */
	ir_wr(SPI_LOOPBACK, 0u);
	ir_wr(SPI_DEMUX_SEL, 0u);
	ir_wr(SPI_CPHA, 0u);
	ir_wr(SPI_CPOL, 0u);
	ir_wr(SPI_DEMUX_OUTPUT_INV, 0u);
	ir_wr(SPI_TRANS_CFG, ir_rd(SPI_TRANS_CFG) & ~2u);
	ir_wr(SPI_DELAY_COUNTERS, 0u);
	ir_wr(GENI_TX_PACKING_CFG0, 0x0007f8feu);
	ir_wr(GENI_TX_PACKING_CFG1, 0x000ffefeu);
	ir_wr(GENI_BYTE_GRAN, 0u);
	ir_wr(SPI_WORD_LEN, 8u - 4u);

	ir_mosi_set_idle_low();
	ir_hw_inited = true;
	strlcpy(ir_err_msg, "ok", sizeof(ir_err_msg));
	printf("nx789j-ir: QUP2 SE2 SPI ready (src=%u Hz fifo=%u fw=%#x)\n",
	    ir_src_hz, ir_fifo_depth, fw);
	return true;
}

static void
ir_recover_locked(void)
{
	ir_wr(GENI_M_CMD_CTRL, 1u << 2);
	for (int i = 0; i < 2000 && !(ir_rd(GENI_M_IRQ_STATUS) & M_CMD_CANCEL); i++) {
		ir_sleep_us(100u);
	}
	if (!(ir_rd(GENI_M_IRQ_STATUS) & M_CMD_CANCEL)) {
		ir_wr(GENI_M_CMD_CTRL, 1u << 1);
		for (int i = 0; i < 2000 && !(ir_rd(GENI_M_IRQ_STATUS) & M_CMD_ABORT); i++) {
			ir_sleep_us(100u);
		}
	}
	ir_wr(GENI_M_IRQ_CLEAR, 0xffffffffu);
	ir_mosi_set_idle_low();
}

static int
ir_spi_transmit_locked(uint32_t carrier_hz, const uint8_t *buf, uint32_t len)
{
	if (ir_quiesced) {
		return ENXIO;
	}
	if (len == 0u || len > NX789J_IR_MAX_BYTES) {
		return EINVAL;
	}
	if (!ir_hw_bringup_locked()) {
		ir_tx_err++;
		ir_last_err = EIO;
		return EIO;
	}

	uint32_t spi_hz = carrier_hz * NX789J_IR_SAMPLES_PER_CYCLE;
	uint32_t divider = (ir_src_hz + spi_hz - 1u) / spi_hz;
	if (divider == 0u) divider = 1u;
	if (divider > 0xfffu) divider = 0xfffu;

	for (int i = 0; (ir_rd(GENI_STATUS) & 1u) != 0u; i++) {
		if (i > 2000) {
			ir_recover_locked();
			break;
		}
		ir_sleep_us(100u);
	}
	ir_wr(GENI_CLK_SEL, ir_clk_sel & 7u);
	ir_wr(GENI_SER_M_CLK_CFG, (divider << 4) | 1u);
	ir_wr(GENI_M_IRQ_CLEAR, 0xffffffffu);
	ir_wr(SPI_RX_TRANS_LEN, 0u);
	ir_wr(SPI_TX_TRANS_LEN, len);
	ir_mosi_set_spi();
	ir_wr(GENI_M_CMD0, SPI_TX_ONLY);

	uint32_t sent = 0u;
	uint32_t status = 0u;
	/* Generous upper bound: 2.5 s wall time for <= 1.05 s bursts. */
	uint64_t deadline = 0ULL;
	clock_interval_to_deadline(2500u, NSEC_PER_MSEC, &deadline);

	while (sent < len) {
		uint32_t used = ir_rd(GENI_TX_FIFO_STATUS) & 0x01ffffffu;
		if (used + 1u < ir_fifo_depth) {
			uint32_t avail = ir_fifo_depth - 1u - used;
			while (avail > 0u && sent < len) {
				uint32_t w = 0u;
				for (uint32_t b = 0u; b < 4u && sent < len; b++) {
					w |= ((uint32_t)buf[sent++]) << (b * 8u);
				}
				ir_wr(GENI_TX_FIFO, w);
				avail--;
			}
		} else {
			status = ir_rd(GENI_M_IRQ_STATUS);
			if (status & M_ERRORS) {
				break;
			}
			if (mach_absolute_time() > deadline) {
				ir_recover_locked();
				ir_tx_err++;
				ir_last_err = ETIMEDOUT;
				strlcpy(ir_err_msg, "tx_fill_timeout", sizeof(ir_err_msg));
				return ETIMEDOUT;
			}
			ir_sleep_us(50u);
		}
	}

	for (;;) {
		status = ir_rd(GENI_M_IRQ_STATUS);
		if (status & (M_CMD_DONE | M_ERRORS)) {
			break;
		}
		if (mach_absolute_time() > deadline) {
			ir_recover_locked();
			ir_tx_err++;
			ir_last_err = ETIMEDOUT;
			strlcpy(ir_err_msg, "tx_done_timeout", sizeof(ir_err_msg));
			return ETIMEDOUT;
		}
		ir_sleep_us(100u);
	}

	ir_wr(GENI_M_IRQ_CLEAR, status | M_CMD_DONE);
	ir_mosi_set_idle_low();

	if (status & M_ERRORS) {
		ir_recover_locked();
		ir_tx_err++;
		ir_last_err = EIO;
		snprintf(ir_err_msg, sizeof(ir_err_msg), "m_err_%#x", status & M_ERRORS);
		return EIO;
	}

	ir_last_carrier_hz = carrier_hz;
	ir_last_spi_hz = ir_src_hz / divider;
	ir_last_bytes = len;
	ir_tx_ok++;
	ir_last_err = 0;
	strlcpy(ir_err_msg, "ok", sizeof(ir_err_msg));
	return 0;
}

static int
rwir_open(__unused dev_t dev, __unused int flags, __unused int devtype, __unused struct proc *p)
{
	return ir_dev_ready ? 0 : ENXIO;
}

static int
rwir_close(__unused dev_t dev, __unused int flags, __unused int devtype, __unused struct proc *p)
{
	return 0;
}

static int
rwir_ioctl(__unused dev_t dev, u_long cmd, caddr_t data, __unused int fflag, __unused struct proc *p)
{
	if ((uint32_t)cmd != RWIR_IOCTL_TRANSMIT) {
		return ENOTTY;
	}
	const struct rwir_tx_req *req = (const struct rwir_tx_req *)(const void *)data;
	uint32_t cycles = 0u;
	lck_mtx_lock(&ir_lock);
	int nbytes = nx789j_ir_encode_pattern(req->carrier_hz, req->pattern_us, req->count,
	    ir_tx_buf, (uint32_t)sizeof(ir_tx_buf), &cycles);
	int err = (nbytes > 0) ? ir_spi_transmit_locked(req->carrier_hz, ir_tx_buf, (uint32_t)nbytes)
	                       : (nbytes < 0 ? -nbytes : EINVAL);
	lck_mtx_unlock(&ir_lock);
	return err;
}

static const struct cdevsw rwir_cdevsw = {
	.d_open     = rwir_open,
	.d_close    = rwir_close,
	.d_read     = eno_rdwrt,
	.d_write    = eno_rdwrt,
	.d_ioctl    = rwir_ioctl,
	.d_stop     = eno_stop,
	.d_reset    = eno_reset,
	.d_select   = eno_select,
	.d_mmap     = eno_mmap,
	.d_strategy = eno_strat,
	.d_type     = D_TTY,
};

static int
sysctl_nx789j_ir_stats(__unused struct sysctl_oid *oidp, __unused void *arg1,
    __unused int arg2, struct sysctl_req *req)
{
	char buf[256];
	lck_mtx_lock(&ir_lock);
	int len = snprintf(buf, sizeof(buf),
	    "ready=%u inited=%u broken=%u proto=%u fifo=%u src_hz=%u spi_hz=%u "
	    "carrier_hz=%u last_bytes=%u tx_ok=%u tx_err=%u err=%d state=%s",
	    ir_dev_ready ? 1u : 0u, ir_hw_inited ? 1u : 0u, ir_broken ? 1u : 0u,
	    ir_fw_proto, ir_fifo_depth, ir_src_hz, ir_last_spi_hz,
	    ir_last_carrier_hz, ir_last_bytes, ir_tx_ok, ir_tx_err, ir_last_err, ir_err_msg);
	lck_mtx_unlock(&ir_lock);
	if (len < 0) return EINVAL;
	if ((size_t)len >= sizeof(buf)) len = (int)sizeof(buf) - 1;
	return SYSCTL_OUT(req, buf, (size_t)len + 1u);
}

SYSCTL_PROC(_hw, OID_AUTO, nx789j_ir_stats, CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_LOCKED,
    NULL, 0, sysctl_nx789j_ir_stats, "A", "NX789J ZTE IR Blaster (QUP2 SE2 SPI) status");

void
nx789j_ir_init(void)
{
	if (ir_dev_ready) {
		return;
	}
	ir_lck_grp = lck_grp_alloc_init("nx789j-ir", LCK_GRP_ATTR_NULL);
	lck_mtx_init(&ir_lock, ir_lck_grp, LCK_ATTR_NULL);
	int maj = cdevsw_add(-1, &rwir_cdevsw);
	if (maj < 0) {
		printf("nx789j-ir: cdevsw_add failed\n");
		return;
	}
	if (devfs_make_node(makedev(maj, 0), DEVFS_CHAR, UID_ROOT, GID_WHEEL, 0600, "redwood-ir") == NULL) {
		printf("nx789j-ir: devfs_make_node failed\n");
		return;
	}
	ir_dev_ready = true;
	printf("nx789j-ir: /dev/redwood-ir ready (standby, QUP2 SE2 spi@888000 / GPIO9 MOSI)\n");
}

void
nx789j_ir_quiesce(void)
{
	ir_quiesced = true;
	if (ir_tlmm != 0 && ir_hw_inited) {
		ir_mosi_set_idle_low();
	}
}
#endif /* KERNEL */
