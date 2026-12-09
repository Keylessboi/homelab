# Hand-written hardware config (Ryzen 5 3600, B550, NVMe boot disk, SAS data disks).
{ ... }:
{
  boot.initrd.availableKernelModules = [
    "nvme"
    "xhci_pci"
    "ahci"
    "usbhid"
    "usb_storage"
    "sd_mod"
    # AMD fTPM, needed for TPM2 LUKS unlock in the systemd initrd.
    "tpm_crb"
    "tpm_tis"
  ];
  boot.kernelModules = [ "kvm-amd" ];

  boot.loader.systemd-boot = {
    enable = true;
    configurationLimit = 20;
  };
  boot.loader.efi.canTouchEfiVariables = true;

  boot.initrd.systemd.enable = true;
  security.tpm2.enable = true;

  hardware.cpu.amd.updateMicrocode = true;
  hardware.enableRedistributableFirmware = true;

  # RX 5500 (Navi 14): amdgpu + Mesa VAAPI for later Immich / ffmpeg use.
  hardware.graphics.enable = true;

  zramSwap.enable = true;

  # /var holds the nixos uid/gid maps; mount it in stage 1.
  fileSystems."/var".neededForBoot = true;
}
