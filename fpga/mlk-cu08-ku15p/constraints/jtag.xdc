# CEP J22 (Bank 91 HD 3.3V) 4-wire JTAG pins for external CMSIS-DAP/FTDI probes.
set_property -dict { PACKAGE_PIN AL10 IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports {jtag_tck}]
set_property -dict { PACKAGE_PIN AJ9  IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports {jtag_tms}]
set_property -dict { PACKAGE_PIN AF9  IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports {jtag_tdi}]
set_property -dict { PACKAGE_PIN AG9  IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW } [get_ports {jtag_tdo}]
# Asynchronous JTAG inputs are synchronized by rapt_jtag_pin_sync; TDO updates on TCK falling edge.
set_false_path -from [get_ports {jtag_tck jtag_tms jtag_tdi}]
set_false_path -to [get_ports {jtag_tdo}]
