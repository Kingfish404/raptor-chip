"""Render native board device trees and update runtime RQIO mappings."""
from pathlib import Path
import re
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "sim/scripts"))
from paddr_config import extend_isa, rva23_extensions  # noqa: E402

STORAGE_BUSES = ("sdhci@42000000", "pci@41000000", "pcie@41000000")
INITRD_ADDRESS = 0x90000000
VBLK_BACKING_BASE = 0x90000000
VBLK_BACKING_SIZE = 32768 * 512


def initrd_address(configuration):
    """Keep the boot image outside the optional disk's default DDR aperture."""
    if configuration.get("virtio_blk"):
        return VBLK_BACKING_BASE + VBLK_BACKING_SIZE
    return INITRD_ADDRESS


def upgrade_rqio_dts(dts, *, blk1):
    """Bring a decompiled FPGA I/O DTB to the current RTC and block slot map."""
    def set_irq(node, irq):
        prop = f"interrupts = <{irq}>;"
        if re.search(r"\binterrupts\s*=", node):
            return re.sub(r"\binterrupts\s*=\s*<[^>]+>;", prop, node)
        return node.replace("};", f"\t{prop}\n\t\t}};")

    # Older FPGA DTBs put a second RTC at the new disk address. Both peripherals
    # use the same PLIC as the root disk. Preserve its declared DMA coherency.
    old_rtc = r"\n\s*rtc@(?:101000|10004000)\s*\{[^{}]*\};"
    if "rtc@10009000" not in dts:
        # Retain the original clock and phandle when relocating a legacy RTC.
        def move_rtc(match):
            node = re.sub(r"rtc@[0-9a-f]+", "rtc@10009000", match[0], count=1)
            node = re.sub(r"(reg\s*=\s*<[^ >]+\s+)\S+", r"\g<1>0x10009000", node, count=1)
            return set_irq(node, 6)

        dts = re.sub(old_rtc, move_rtc, dts, count=1)
    dts = re.sub(old_rtc, "", dts)
    dts = re.sub(r'/rtc@(?:101000|10004000)"', '/rtc@10009000"', dts)
    root_disk = re.search(r"\n\s*[\w,-]+@10001000\s*\{([^{}]*)\};", dts)
    if blk1 and not root_disk:
        raise ValueError("the second RQIO disk requires a base DTB with the root disk at 0x10001000")
    anchor = root_disk or re.search(r"\n\s*[\w,-]+@10003000\s*\{([^{}]*)\};", dts)
    if not anchor:
        return dts
    parent = re.search(r"interrupt-parent\s*=\s*<[^>]+>;", anchor[1])
    parent_prop = parent[0] if parent else ""
    nodes = ""
    if "rtc@10009000" not in dts:
        nodes += f"""
        rtc@10009000 {{
            compatible = "google,goldfish-rtc";
            reg = <0 0x10009000 0 0x1000>;
            {parent_prop}
            interrupts = <6>;
        }};"""
    if blk1:
        seed = re.search(r"\n\s*[\w,-]+@10004000\s*\{[^{}]*\};", dts)
        if seed:
            # Keep phandles and place the root disk first, even for QEMU DTBs
            # whose MMIO transports were listed in descending address order.
            nodes += set_irq(seed[0], 7)
            dts = dts[:seed.start()] + dts[seed.end():]
        else:
            coherency = re.search(r"dma-(?:non)?coherent;", anchor[1])
            nodes += f"""
        virtio_mmio@10004000 {{
            compatible = "virtio,mmio";
            reg = <0 0x10004000 0 0x1000>;
            {parent_prop}
            interrupts = <7>;
            {coherency[0] if coherency else ""}
        }};"""
    primary = set_irq(anchor[0], 3) if root_disk else anchor[0]
    return dts.replace(anchor[0], primary + nodes, 1)


def rewrite_io_dtb(source, dest, *, rqio=False, blk1=False, remove=()):
    """Apply the selected board I/O map to a binary tree, optionally in place."""
    original = subprocess.check_output(
        ["dtc", "-I", "dtb", "-O", "dts", source], text=True, stderr=subprocess.DEVNULL,
    )
    dts = upgrade_rqio_dts(original, blk1=blk1) if rqio else original
    for name in remove:
        # Only remove leaf nodes. Match the complete name including its unit address.
        pattern = r"\n\s*" + re.escape(name) + r"\s*\{[^{}]*\};"
        dts = re.sub(pattern, "", dts)
    if dts != original or dest != source:
        data = subprocess.check_output(["dtc", "-q", "-I", "dts", "-O", "dtb"], input=dts.encode())
        dest.write_bytes(data)


def render_board_dts(args, ram_bytes, board, reg, dma_coherent):
    """Describe the selected board profile, address map and CPU configuration."""
    io_soc = bool(getattr(args, "virtio_net", 0) or getattr(args, "qemu_bridge", 0))
    ethernet = ""
    # With VirtIO-Net / RQIO enabled, the stream bridge owns the board MAC; Linux must not bind it.
    if getattr(args, "ethernet", 0) and not io_soc:
        ethernet = '''
        ethernet@18000000 {
            compatible = "raptor,ethernet-v1";
            reg = <0 0x18000000 0 0x10000>;
            interrupt-parent = <&plic>; interrupts = <2>;
            local-mac-address = [02 52 41 50 05 01];
            phy-mode = "rgmii-txid";
            phy-handle = <&eth_phy>;
            mdio {
                #address-cells = <1>; #size-cells = <0>;
                eth_phy: ethernet-phy@1 { reg = <1>; };
            };
        };
'''
    if getattr(args, "cm005_bridge", 0):
        ethernet = '''
        bridge@18000000 {
            compatible = "raptor,cm005-forwarder-v1";
            reg = <0 0x18000000 0 0x1000>;
        };
'''
    if getattr(args, "cm005_ethernet", 0) and not io_soc:
        layout = board["cm005_cpu_ethernet"]
        base = {key: int(layout[key], 0) for key in ("phy_base", "csr_base", "buffer_base")}
        mac = layout["mac"].replace(":", " ")
        buffer_bytes = (layout["rx_slots"] + layout["tx_slots"]) * layout["slot_size"]
        ethernet += f'''
        ethernet@{base['csr_base']:x} {{
            compatible = "litex,liteeth";
            reg = <0 0x{base['csr_base']:x} 0 0x100>,
                  <0 0x{base['phy_base']:x} 0 4>,
                  <0 0x{base['buffer_base']:x} 0 0x{buffer_bytes:x}>;
            reg-names = "mac", "mdio", "buffer";
            interrupt-parent = <&plic>; interrupts = <2>;
            local-mac-address = [{mac}];
            litex,rx-slots = <{layout['rx_slots']}>;
            litex,tx-slots = <{layout['tx_slots']}>;
            litex,slot-size = <{layout['slot_size']}>;
        }};
'''
    prop = "dma-coherent;" if dma_coherent else "dma-noncoherent;"
    io_dma_prop = "\n            " + prop
    clk_nodes = """        wdt_clk: wdt-clock {
            compatible = "fixed-clock";
            #clock-cells = <0>;
            clock-frequency = <1000000>;
        };
"""
    if getattr(args, "qemu_bridge", 0):
        clk_nodes += """        sdhci_clk: sdhci-clock {
            compatible = "fixed-clock";
            #clock-cells = <0>;
            clock-frequency = <50000000>;
        };
"""
    root_clocks = f"    clocks {{\n{clk_nodes}    }};\n"
    io_dts = """
        rtc@10009000 {
            compatible = "google,goldfish-rtc";
            reg = <0 0x10009000 0 0x1000>;
            interrupt-parent = <&plic>;
            interrupts = <6>;
        };
        watchdog@1000a000 {
            compatible = "snps,dw-wdt";
            reg = <0 0x1000a000 0 0x1000>;
            clocks = <&wdt_clk>;
            interrupt-parent = <&plic>;
            interrupts = <8>;
            timeout-sec = <120>;
        };
"""
    if io_soc:
        io_dts += f"""
        virtio_net: virtio_mmio@10002000 {{
            compatible = "virtio,mmio";
            reg = <0 0x10002000 0 0x1000>;
            interrupt-parent = <&plic>;
            interrupts = <2>;{io_dma_prop}
        }};
"""
    if getattr(args, "qemu_bridge", 0):
        io_dts += f"""
        virtio_blk0: virtio_mmio@10001000 {{
            compatible = "virtio,mmio";
            reg = <0 0x10001000 0 0x1000>;
            interrupt-parent = <&plic>;
            interrupts = <3>;{io_dma_prop}
        }};
        virtio_mmio@10003000 {{
            compatible = "virtio,mmio";
            reg = <0 0x10003000 0 0x1000>;
            interrupt-parent = <&plic>;
            interrupts = <5>;{io_dma_prop}
        }};
        virtio_blk1: virtio_mmio@10004000 {{
            compatible = "virtio,mmio";
            reg = <0 0x10004000 0 0x1000>;
            interrupt-parent = <&plic>;
            interrupts = <7>;{io_dma_prop}
        }};
        sdhci@42000000 {{
            compatible = "arasan,sdhci-8.9a", "generic-sdhci";
            reg = <0 0x42000000 0 0x1000>;
            interrupt-parent = <&plic>;
            interrupts = <4>;
            clocks = <&sdhci_clk>, <&sdhci_clk>;
            clock-names = "clk_xin", "clk_ahb";
            clock-frequency = <50000000>;{io_dma_prop}
        }};
        pci@41000000 {{
            compatible = "pci-host-ecam-generic";
            device_type = "pci";
            #address-cells = <3>;
            #size-cells = <2>;
            #interrupt-cells = <1>;
            bus-range = <0x00 0x00>;
            reg = <0 0x41000000 0 0x01000000>;
            ranges = <0x02000000 0x0 0x50000000 0 0x50000000 0 0x10000000>;{io_dma_prop}
            interrupt-map-mask = <0x0 0x0 0x0 0x7>;
            interrupt-map =
                <0x0 0x0 0x0 0x1 &plic 11>,
                <0x0 0x0 0x0 0x2 &plic 12>,
                <0x0 0x0 0x0 0x3 &plic 13>,
                <0x0 0x0 0x0 0x4 &plic 14>;
        }};
"""
    def cells(name):
        return f"0 0x{reg[name]['base']:x} 0 0x{reg[name]['size']:x}"

    if getattr(args, "blitter", 0):
        io_dts += f"""
        blitter@{reg['blitter']['base']:x} {{
            compatible = "raptor,2d-blitter-v1";
            reg = <{cells('blitter')}>;
            interrupt-parent = <&plic>;
            interrupts = <15>;{io_dma_prop}
        }};
"""
    if getattr(args, "virtio_blk", 0):
        io_dts += f"""
        virtio_blk@{reg['virtio_blk_local']['base']:x} {{
            compatible = "virtio,mmio";
            reg = <{cells('virtio_blk_local')}>;
            interrupt-parent = <&plic>;
            interrupts = <16>;{io_dma_prop}
        }};
"""

    vector = bool(getattr(args, "vector", 0))
    profile = getattr(args, "rva23u64", args.xlen == 64 and vector)
    extra_extensions = rva23_extensions() if profile else []
    if vector:
        extra_extensions.append("v")
    isa = extend_isa(f"rv{args.xlen}imafdc_zicsr_zifencei_zicntr", extra_extensions)
    base, *suffixes = isa.split("_")
    extensions = ", ".join(f'"{extension}"' for extension in (*base[4:], *suffixes))
    cache_block_sizes = "".join(f"            riscv,{name}-block-size = <64>;\n"
                                for name in ("cbom", "cbop", "cboz")) if profile else ""
    nharts = getattr(args, "nharts", 1)
    if nharts == 1:
        cpu_nodes = f"""        cpu@0 {{
            device_type = "cpu"; reg = <0>; status = "okay"; compatible = "riscv";
            riscv,isa = "{isa}";
            riscv,isa-base = "rv{args.xlen}i";
            riscv,isa-extensions = {extensions};
{cache_block_sizes}            mmu-type = "riscv,sv{'32' if args.xlen == 32 else '48'}";
            clock-frequency = <{args.clock_mhz * 1_000_000}>;
            cpu_intc: interrupt-controller {{
                #address-cells = <0>; #interrupt-cells = <1>;
                interrupt-controller; compatible = "riscv,cpu-intc";
            }};
        }};"""
        clint_irqs = "<&cpu_intc 3 &cpu_intc 7>"
        plic_irqs = "<&cpu_intc 11 &cpu_intc 9>"
    else:
        cpu_list = []
        clint_entries = []
        plic_entries = []
        for h in range(nharts):
            lbl = f"cpu{h}_intc"
            cpu_list.append(f"""        cpu@{h} {{
            device_type = "cpu"; reg = <{h}>; status = "okay"; compatible = "riscv";
            riscv,isa = "{isa}";
            riscv,isa-base = "rv{args.xlen}i";
            riscv,isa-extensions = {extensions};
{cache_block_sizes}            mmu-type = "riscv,sv{'32' if args.xlen == 32 else '48'}";
            clock-frequency = <{args.clock_mhz * 1_000_000}>;
            {lbl}: interrupt-controller {{
                #address-cells = <0>; #interrupt-cells = <1>;
                interrupt-controller; compatible = "riscv,cpu-intc";
            }};
        }};""")
            clint_entries.append(f"&{lbl} 3 &{lbl} 7")
            plic_entries.append(f"&{lbl} 11 &{lbl} 9")
        cpu_nodes = "\n".join(cpu_list)
        clint_irqs = "<" + " ".join(clint_entries) + ">"
        plic_irqs = "<" + " ".join(plic_entries) + ">"
    ram_base = reg["main_ram"]["base"]
    ram_reg = (f"0x{ram_base >> 32:x} 0x{ram_base & 0xffffffff:x} "
               f"0x{ram_bytes >> 32:x} 0x{ram_bytes & 0xffffffff:x}")
    pmu_raw = (
        "\n        riscv,raw-event-to-mhpmcounters =\n"
        "            <0x0 0x1 0xffffffff 0xffffffff 0x00000008>;"
    ) if profile else ""
    pmu_node = f"""    pmu {{
        compatible = "riscv,pmu";
        riscv,event-to-mhpmcounters =
            <0x00001 0x00001 0x00000001>,
            <0x00002 0x00002 0x00000004>;{pmu_raw}
    }};"""
    reservations = ""
    if ram_bytes >= 0x40000000:
        reservations += """        warm_reboot@bfc00000 {
            reg = <0 0xbfc00000 0 0x400000>;
            no-map;
        };
"""
    if getattr(args, "virtio_blk", 0):
        # Keep the default 32768-sector AXI backing store out of the OS allocator.
        if ram_base + ram_bytes < VBLK_BACKING_BASE + VBLK_BACKING_SIZE:
            raise ValueError("the local VirtIO disk at 0x90000000 needs DDR (--memory ddr)")
        reservations += f"""        virtio_blk_backing@{VBLK_BACKING_BASE:x} {{
            reg = <0 0x{VBLK_BACKING_BASE:x} 0 0x{VBLK_BACKING_SIZE:x}>;
            no-map;
        }};
"""
    reserved_mem = f"""    reserved-memory {{
        #address-cells = <2>;
        #size-cells = <2>;
        ranges;
{reservations}    }};
""" if reservations else ""
    return f"""/dts-v1/;
/ {{
    #address-cells = <2>;
    #size-cells = <2>;
    compatible = "{board['compatible']}";
    model = "{board['model']}";
    aliases {{ serial0 = &uart; }};
    chosen {{ stdout-path = "serial0:115200n8";
              bootargs = "console=ttyS0,115200 earlycon=sbi"; }};
    cpus {{
        #address-cells = <1>;
        #size-cells = <0>;
        timebase-frequency = <{10000000 if getattr(args, 'sampling', False) else 1000000}>;
{cpu_nodes}
    }};
{pmu_node}
    memory@{ram_base:x} {{ device_type = "memory";
        reg = <{ram_reg}>; }};
{reserved_mem}    reboot {{
        compatible = "syscon-reboot";
        regmap = <&finisher>;
        offset = <0>;
        value = <0x7777>;
    }};
    poweroff {{
        compatible = "syscon-poweroff";
        regmap = <&finisher>;
        offset = <0>;
        value = <0x5555>;
    }};
{root_clocks}    soc {{
        #address-cells = <2>; #size-cells = <2>; compatible = "simple-bus"; ranges;
        finisher: syscon@100000 {{
            compatible = "sifive,test1", "sifive,test0", "syscon";
            reg = <{cells('finisher')}>;
        }};
        clint@{reg['clint']['base']:x} {{ compatible = "riscv,clint0";
            reg = <{cells('clint')}>; interrupts-extended = {clint_irqs}; }};
        plic: interrupt-controller@{reg['plic']['base']:x} {{
            compatible = "riscv,plic0"; reg = <{cells('plic')}>;
            #address-cells = <0>; #interrupt-cells = <1>; interrupt-controller;
            interrupts-extended = {plic_irqs}; riscv,ndev = <31>;
        }};
        uart: serial@{reg['ns16550']['base']:x} {{ compatible = "ns16550a";
            reg = <{cells('ns16550')}>; clock-frequency = <{args.clock_mhz * 1_000_000}>;
            current-speed = <115200>; reg-shift = <0>; reg-io-width = <1>;
            interrupt-parent = <&plic>; interrupts = <1>;
            fifo-size = <1>; tx-threshold = <0>; no-loopback-test;
        }};
{ethernet}{io_dts}
    }};
}};
"""
