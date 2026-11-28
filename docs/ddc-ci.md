# DDC/CI observations

On the tested G32X, VCP brightness (`0x10`) accepted a change from 0 to 1 and a return to 0. The input selector (`0x60`) reported `0x0F` while the Mac was connected over USB-C. The capabilities string listed `0x0F`, `0x11`, `0x12`, and `0x1A`. Only one source was connected, so the other codes have no verified physical port mapping here.

The capabilities string advertised MCCS 2.5 and VCP `0x8A`. A Get VCP request for `0x8A` returned unsupported.
