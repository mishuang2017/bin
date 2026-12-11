PF0=0000:08:00.0; PF1=0000:08:00.1
IMG=harbor.mellanox.com/linux-verification/pfwctl-py310-2_x86_64
# 1. one VF per PF, unbind, PFs to switchdev
for pf in $PF0 $PF1; do echo 1 > /sys/bus/pci/devices/$pf/sriov_numvfs; done
VF0=$(basename $(readlink -f /sys/bus/pci/devices/$PF0/virtfn0))
VF1=$(basename $(readlink -f /sys/bus/pci/devices/$PF1/virtfn0))
for vf in $VF0 $VF1; do echo $vf > /sys/bus/pci/drivers/mlx5_core/unbind; done
devlink dev eswitch set pci/$PF0 mode switchdev
devlink dev eswitch set pci/$PF1 mode switchdev
# 2. enable FW local eswitch support (CX8 CR space, secure FW backdoor)
mcra $PF0 0x3ffffffc 0x80000000
mcra $PF0 0x1a01aa0.20:1 1
mcra $PF0 0x1a0418c.15:1 1
mcra $PF0 0x3ffffffc 0x90000000
# 3. grant hca_caps_2.local_eswitch to VF0 of each PF (VF must be unbound)
for dev in fwctl0 fwctl1; do
  docker run --privileged --rm --network host --cap-add=ALL -v /dev:/dev \
    -v /auto/sw/regression/sw_net_ver_tools/pfwctl/x86_64:/pfwctl $IMG \
    python3 set_hca_cap.py --device $dev --cap local_eswitch --value 1 --function-id 1 --function-id-type 0
done
# 4. bind VFs, move each to switchdev (nested eswitch)
for vf in $VF0 $VF1; do echo $vf > /sys/bus/pci/drivers/mlx5_core/bind; sleep 2; devlink dev eswitch set pci/$vf mode switchdev; done
# 5. fails on OFED 27.01, passes upstream
devlink dev param set pci/$VF0 name esw_multiport value true cmode runtime
dmesg | grep 'Failed to create LAG'
