#!/bin/bash
# Manual reproducer for the RX CHECKSUM_COMPLETE mismatch seen in
# jinx test-ovs-dpdk-decap-encap.sh (hw csum failure on tunnel2).
#
#  peer (c-234-234-1-006)                dut (c-234-234-1-005, OVS-DOCA)                     dut netns ns0
#  tunnel1 vxlan 42  1.1.1.8  <-wire->  br-phy 7.7.7.7 | br-int (NORMAL) | br-phy-2 8.8.8.7  <->  VF0 8.8.8.8
#  enp8s0f0 7.7.7.8                      [HW tnl_pop vxlan]  ->  [HW tnl_push geneve] -> r0      tunnel2 geneve 43 2.2.2.8
#
# Failing direction: peer -> wire -> eswitch decap + encap -> VF0 RX.
#
# usage: csum_repro.sh dut|peer|clean-dut|clean-peer|check|traffic|capture [file]
#   run "dut" on 005 and "peer" on 006, then "capture" (or "traffic" and
#   "check") on 005.

PF=${PF:-enp8s0f0}
PCI=${PCI:-0000:08:00.0}
VF=${PF}v0
REP=${PF}r0
NS=ns0
CSUM_CHECK=${CSUM_CHECK:-/images/cmi/mi/csum_check.py}

DUT_UL_IP=7.7.7.7
PEER_UL_IP=7.7.7.8
OVS_VF_IP=8.8.8.7
VF_IP=8.8.8.8
PEER_OVL_IP=1.1.1.8
VF_OVL_IP=2.2.2.8
VXLAN_KEY=42
GENEVE_KEY=43

run() { echo "+ $*"; "$@"; }
nsx() { ip netns exec $NS "$@"; }

dut() {
	set -e
	# switchdev with one VF
	run sh -c "echo 0 > /sys/bus/pci/devices/$PCI/sriov_numvfs"
	run devlink dev eswitch set pci/$PCI mode switchdev
	run sh -c "echo 1 > /sys/bus/pci/devices/$PCI/sriov_numvfs"
	udevadm settle
	run ip addr flush dev $PF
	run ip link set $PF up
	run ip link set $REP up

	# OVS-DOCA, HW offload on unless HW_OFFLOAD=false
	run ovs-vsctl --no-wait set Open_vSwitch . other_config:doca-init=true
	run ovs-vsctl --no-wait set Open_vSwitch . other_config:hw-offload=${HW_OFFLOAD:-true}
	run systemctl restart openvswitch-switch

	# underlay toward the wire / peer
	run ovs-vsctl add-br br-phy -- set bridge br-phy datapath_type=netdev fail_mode=standalone
	run ovs-vsctl add-port br-phy $PF -- set interface $PF type=doca
	# underlay toward VF0
	run ovs-vsctl add-br br-phy-2 -- set bridge br-phy-2 datapath_type=netdev fail_mode=standalone
	run ovs-vsctl add-port br-phy-2 $REP -- set interface $REP type=doca
	# overlay: bridge vxlan 42 <-> geneve 43
	run ovs-vsctl add-br br-int -- set bridge br-int datapath_type=netdev fail_mode=standalone
	run ovs-vsctl add-port br-int vxlan_br-int_0 -- set interface vxlan_br-int_0 type=vxlan \
		options:remote_ip=$PEER_UL_IP options:key=$VXLAN_KEY
	run ovs-vsctl add-port br-int geneve_br-int_1 -- set interface geneve_br-int_1 type=geneve \
		options:remote_ip=$VF_IP options:key=$GENEVE_KEY

	# tunnel endpoint IPs live on the OVS internal ports
	run ip addr add $DUT_UL_IP/24 dev br-phy
	run ip link set br-phy up
	run ip addr add $OVS_VF_IP/24 dev br-phy-2
	run ip link set br-phy-2 up

	# VF0 + kernel geneve in ns0
	run ip netns add $NS
	run ip link set $VF netns $NS
	run nsx ip addr add $VF_IP/24 dev $VF
	run nsx ip link set $VF up
	run nsx ip link add tunnel2 type geneve id $GENEVE_KEY remote $OVS_VF_IP
	run nsx ip link set tunnel2 mtu 1400 up
	run nsx ip addr add $VF_OVL_IP/24 dev tunnel2
	run nsx ip route add ${PEER_OVL_IP%.*}.0/24 dev tunnel2
	echo "VF0 ifindex in $NS: $(nsx cat /sys/class/net/$VF/ifindex)"
}

peer() {
	set -e
	run ip addr flush dev $PF
	run ip addr add $PEER_UL_IP/24 dev $PF
	run ip link set $PF up
	run ip link add tunnel1 type vxlan id $VXLAN_KEY remote $DUT_UL_IP local $PEER_UL_IP \
		dstport 4789 dev $PF
	run ip link set tunnel1 mtu 1400 up
	run ip addr add $PEER_OVL_IP/24 dev tunnel1
	run ip route add ${VF_OVL_IP%.*}.0/24 dev tunnel1
}

clean_dut() {
	ip netns del $NS 2>/dev/null
	for br in br-int br-phy-2 br-phy; do run ovs-vsctl --if-exists del-br $br; done
}

clean_peer() {
	ip link del tunnel1 2>/dev/null
	ip addr flush dev $PF
}

traffic() {
	# ping: replies take the failing path; iperf -R: peer sends to VF0
	run nsx ping -c 5 $PEER_OVL_IP
	echo "for bulk RX on VF0: on peer run 'iperf3 -s -B $PEER_OVL_IP', then:"
	echo "  ip netns exec $NS iperf3 -c $PEER_OVL_IP -R -t 10"
}

check() {
	echo "== offloaded datapath flows"
	ovs-appctl dpctl/dump-flows -m | grep -E 'offloaded:yes' | \
		sed -E 's/.*(in_port\([^)]*\)).*(packets:[0-9]+).*actions:([^ ]*).*/\1 \2 \3/'
	echo "== VF0 csum counters"
	nsx ethtool -S $VF | grep -E 'rx_csum_(complete|unnecessary|none)'
	echo "== dmesg"
	dmesg | grep -c 'hw csum failure' | sed 's/^/hw csum failure count: /'
	echo "== bpftrace probe (stop with ^C, then csum_check.py /tmp/csum.txt):"
	echo "  BPFTRACE_MAX_STRLEN=200 bpftrace -e 'kprobe:napi_gro_receive { \$s=(struct sk_buff *)arg1;" \
	     "if (\$s->dev->ifindex == $(nsx cat /sys/class/net/$VF/ifindex) && \$s->len == 134) {" \
	     "printf(\"csum %x data %r\\n\", \$s->csum, buf(\$s->data, 134)); } }' > /tmp/csum.txt"
}

capture() {
	# probe VF0 RX, ping twice with a gap so the flows age out between rounds
	# (first packet of each round: SW slow path; the rest: HW decap+encap)
	local out=${2:-/tmp/csum.txt} ifx before
	ifx=$(nsx cat /sys/class/net/$VF/ifindex)
	before=$(dmesg | grep -c 'hw csum failure')
	BPFTRACE_MAX_STRLEN=200 timeout -s INT 30 bpftrace -o $out -e "kprobe:napi_gro_receive {
		\$s = (struct sk_buff *)arg1;
		if (\$s->dev->ifindex == $ifx && \$s->len == 134) {
			printf(\"csum %x data %r\n\", \$s->csum, buf(\$s->data, 134));
		} }" &
	sleep 3
	run nsx ping -c 5 -i 0.5 $PEER_OVL_IP
	echo "waiting 15s for flows to age out"
	sleep 15
	run nsx ping -c 5 -i 0.5 $PEER_OVL_IP
	wait
	python3 $CSUM_CHECK $out
	echo "new hw csum failure: $(( $(dmesg | grep -c 'hw csum failure') - before ))"
}

case "$1" in
dut)        dut ;;
capture)    capture "$@" ;;
peer)       peer ;;
clean-dut)  clean_dut ;;
clean-peer) clean_peer ;;
traffic)    traffic ;;
check)      check ;;
*)          sed -n '2,15p' "$0"; exit 1 ;;
esac
