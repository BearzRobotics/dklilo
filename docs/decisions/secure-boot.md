# Secure Boot with the user's own keys

**Decision.** dklilo supports Secure Boot for people who sign it and their
kernels with their own keys. The firmware does all verification, inside
`LoadImage`. This replaces the SPEC's former non-goal. The user guide, with
what is not protected, is `docs/secure-boot.md`.

- With `SecureBoot` set (or unreadable), nothing can be typed at the menu
  without the configuration's password, and without a usable password
  there is no manual prompt at all. This overrides, under Secure Boot only,
  the earlier decision that a broken configuration may open the prompt without
  a password.
- `install-uefi` replaces a signed loader with an unsigned one only with
  `--replace-signed`. A separate flag, because installers already pass `--yes`,
  and `--force` is about other loaders: a warning alone would scroll past in an
  update script.
- `dklilo efi-loader` exports the built-in loader, and `--loader` takes the
  signed copy back, so that no private key is ever needed by the tool or an
  image build.

**Kernels are loaded from memory with a device path.** On OVMF (Ubuntu
`ovmf` 2025.11) with Secure Boot on, `LoadImage` of a buffer with no device
path fails with `invalid_parameter` even for a correctly signed image. So
dklilo passes a vendor media path of its own. Zig's `loadImage` wrapper takes
a buffer or a path, not both, so the function pointer is called directly. The
path must not resolve to a firmware volume: edk2 classes images by their path
(`GetImageType` in SecurityPkg/Library/DxeImageVerificationLib) and one from
a firmware volume is treated as part of the firmware. The vendor path matches
no volume or device. `tests/qemu/l13-secureboot.sh` checks that unsigned and
untrusted images loaded this way are refused. Other firmware has not been
tried.

**Alternatives.**

- *shim and MOK:* would boot on machines with only Microsoft's keys, but needs
  a shim that Microsoft has signed for this project, SBAT, and dklilo verifying
  kernels through shim's protocol. Far more code and process than using one's
  own keys.
- *dklilo verifying signatures, of the configuration and initramfs too:*
  would close the gaps listed in the guide, but puts signature and policy code
  in the loader and needs a signing step for every configuration change. Not
  ruled out; it needs its own design.
- *Allowing the manual prompt when there is no usable configuration:* easier
  recovery, but anyone able to damage the configuration would get a command
  line without a password.

**Consequences.** A broken configuration under Secure Boot needs other boot
media or the firmware setup to recover. Every dklilo or kernel update needs
signing. The 32-bit ARM loader can't be signed with `sbsigntool` 0.9.4.
