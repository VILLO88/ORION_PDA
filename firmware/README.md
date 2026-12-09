# Firmware

Firmware updates are installed with the ORION Companion app.

Every released version is also attached to the
[Releases](https://github.com/VILLO88/ORION_PDA/releases) of this repository
(tags `firmware-V3-0.xx`), as the `.bin` the Companion installs. To flash one
by hand, put ORION in DFU mode (`dfu` on the USB console) and run:

```
STM32_Programmer_CLI -c port=usb1 -w "V3 0.33.bin" 0x08000000 -v -g 0x08000000
```

The firmware is for the ORIONV3_MESH boards. Its source code is not public.
