#!/bin/bash
set -e

# Static global (and important) variables
IMAGE_MOUNT='/tmp/debian'
TEST_SERVER='google.com'
MIRROR_DEBIAN='https://deb.debian.org/debian'

help_cmd() {
	printf "Usage:\n %s [options] [commands]\n" $0
	printf "Description:\n"
	printf " This tool was created to auto-build the Debian GNU/Linux to RAW images\n"
	printf "Commands:\n"
	printf " -o    Output of image's path\n"
	printf " -s    Define the image size\n"
	printf "       Must to be <size> to bytes or\n"
	printf "       <size>[K,M,G]\n"
	printf "Options:\n"
	printf " -f    Define the main partition format (default is ext4)\n"
	printf " -g    Set the partition table to GPT (UEFI) - default\n"
	printf " -m    Set the partition table to GPT (BIOS)\n"
	printf " -d    Delete the mountpoint after all\n"
	printf " -H    Define the hostname\n"
	printf " -u    Umount the image before installation\n"
	printf " -v    Enable the verbose mode\n"
	printf " -h    Show this menu\n"
	exit 0
}

# If VERBOSE variable is equal to 1, VERBOSE is activated
# Otherwise, VERBOSE is deactivated
run() { { [ $VERBOSE -eq 1 ] && "$@"; } || "$@" >/dev/null 2>&1; }

# Processing parameters
while getopts ":muhvgbdH:f:s:o:" OPTS; do
	case $OPTS in
		m) # Sets table partition type (GPT for BIOS)
			LABEL_PART='gpt_bios'
			;;
		g) # Sets table partition type (GPT)
			LABEL_PART='gpt'
			;;
		v) # Sets verbosity
			VERBOSE=1
			;;
		u) # Umount the image on exit
			UMOUNT_EXIT='yes'
			;;
		d) # Delete IMAGE_MOUNT after all
			DELETE_DIRECTORY='yes'
			;;
		f) # Partition format
			FS_FORMAT=$OPTARG
			;;
		H) # Machine's name (hostname)
			HOST_NAME=$OPTARG
			;;
		s) # Image's size
			SIZE=$OPTARG
			;;
		o) # Image's output
			FILE=$OPTARG
			;;
		h) # Shows help
			help_cmd
			;;
		\?) # Invalid option
			printf "Invalid option: -%s\n" "$OPTARG"
			exit 1
			;;
	esac
done

# Check whether the program is running as root
if [ $EUID -ne 0 ]; then
	printf "Run it as root\n"
	exit 1
fi

# SIZE and FILE are important arguments
[[ -z "$FILE" || -z "$SIZE" ]] && exit 1

# If the FILE exists, then exit
if [ -f $FILE ]; then
	printf "[*] The file already exists"
	exit 1
fi

# The default format is ext4
[ -z "$FS_FORMAT" ] && FS_FORMAT=ext4

# It defines VERBOSE, otherwise VERBOSE is 0
[ -z "$VERBOSE" ] && VERBOSE=0

# The default hostname is 'localhost'
[ -z "$HOST_NAME" ] && HOST_NAME='localhost'

# If not defined, by default is GPT (UEFI)
[ -z "$LABEL_PART" ] && LABEL_PART='gpt'

# Checking the tools
for i in debootstrap sfdisk lsof mkfs.fat mkfs."$FS_FORMAT"; do
	printf "[*] Checking %s..." "$i"

	if command -v "$i" >/dev/null 2>&1; then
		printf "OK!\n"
	else
		printf "Failed!\n"
		printf "[E] You don't have %s installed in your system\n" "$i"
		exit 1
	fi
done

# Install custom packages after base system
shift $((OPTIND - 1))

# Creating the RAW image
printf "[+] Creating the RAW image...\n"
run dd if=/dev/zero of="$FILE" bs=1 count=0 seek="$SIZE" status=progress

# Mapping the loop
printf "[*] Mapping "$FILE"...\n"
LOOP_BLOCK=$(losetup -Pf --show "$FILE")

# Formating the loop layout block
printf "[+] Creating the layout device...\n"
case $LABEL_PART in
	gpt_bios)
		# Boot:                  BIOS
		# Label:                 GPT
		# First partition (p1):  BIOS boot (1M)
		# Second partition (p2): Linux
		run sh -c "sfdisk $LOOP_BLOCK" <<-'EOF'
			label: gpt
			,1M,21686148-6449-6E6F-744E-656564454649,
			,,0FC63DAF-8483-4772-8E79-3D69D8477DE4,
		EOF
		;;
	*)
		# Boot:                  UEFI
		# Label:                 GPT
		# First partition (p1):  EFI
		# Second partition (p2): Linux
		run sh -c "sfdisk $LOOP_BLOCK" <<-'EOF'
			label: gpt
			,100M,C12A7328-F81F-11D2-BA4B-00A0C93EC93B,
			,,0FC63DAF-8483-4772-8E79-3D69D8477DE4,
		EOF
		;;
esac

# Formatting the partitions
printf "[*] Formatting partitions...\n"
sudo sh <<EOF
run mkfs.fat -F32 "$LOOP_BLOCK"p1
run mkfs."$FS_FORMAT" "$LOOP_BLOCK"p2
EOF

if mountpoint -q "$IMAGE_MOUNT" >/dev/null 2>&1; then
	printf "[E] %s is already mounted. Try umount it manually" "$IMAGE_MOUNT"
	exit 1
fi

printf "[*] Mounting the partitions...\n"
case $LABEL_PART in
	gpt_bios)
		mount --mkdir -o rw,noatime,errors=remount-ro "$LOOP_BLOCK"p2 "$IMAGE_MOUNT"
	;;

	*)
		mount --mkdir -o rw,noatime,errors=remount-ro "$LOOP_BLOCK"p2 "$IMAGE_MOUNT"	
		mount --mkdir -o rw,noatime,errors=remount-ro "$LOOP_BLOCK"p1 "$IMAGE_MOUNT"/boot/efi
	;;
esac

# Installation system
printf "[*] Waiting the network connection..."
while true; do
	if ping -c 1 $TEST_SERVER >/dev/null 2>&1; then
		printf "OK!\n"
		break
	fi

	sleep 0.3
done

[ $VERBOSE -eq 0 ] && \
	printf "[*] Downloading Debian..."

run debootstrap --arch amd64 stable "$IMAGE_MOUNT" "$MIRROR_DEBIAN"

[ $VERBOSE -eq 0 ] && \
	printf "done!\n"

printf "[*] Mounting pseudo-filesystem in %s..." "$IMAGE_MOUNT" 
for i in dev dev/pts etc/resolv.conf proc sys; do
	mount --bind /"$i" "$IMAGE_MOUNT"/"$i"
done
printf "OK!\n"

if [ $# -ge 1 ]; then
	printf "[*] Installing %s..." "$*"
	run chroot "$IMAGE_MOUNT" /bin/sh <<-EOF
	apt-get update
	apt-get upgrade -y
	apt-get install -y $*
	EOF
	printf "done!\n"
fi

# Setting locale.gen
printf "[*] Checking locales...\n"
if ! run chroot "$IMAGE_MOUNT" /bin/sh -c "command -v locale-gen" 2>&1; then
	run chroot "$IMAGE_MOUNT" /bin/sh -c "apt-get install -y locales"
fi

printf "[*] Setting locale.gen...\n"
sed -i 's/# en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' \
	"${IMAGE_MOUNT}/etc/locale.gen"

printf "[*] Generating locales...\n"
run chroot "$IMAGE_MOUNT" /bin/sh -c "locale-gen"

# Setting locale.conf
printf "[*] Setting locale.conf...\n"
cat <<EOF > ${IMAGE_MOUNT}/etc/locale.conf
LANG=en_US.UTF-8
LC_COLLATE=C
EOF

# Setting hostname
printf "[*] Setting hostname...\n"
cat <<EOF > ${IMAGE_MOUNT}/etc/hostname
$HOST_NAME
EOF

# Setting hosts
printf "[*] Setting hosts...\n"
cat <<EOF > ${IMAGE_MOUNT}/etc/hosts
127.0.0.1    localhost
127.0.1.1    $HOST_NAME
::1          localhost ip6-localhost
EOF

# Setting fstab
printf "[*] Setting fstab...\n"
case $LABEL_PART in
	gpt_bios)
		ROOT_PART=$(blkid | \
			awk -v VAR="${LOOP_BLOCK}p2" '{ \
			if ($1 ~ VAR) { \
				gsub("\"", ""); \
				print $2 \
			}}')

		cat <<-EOF > "$IMAGE_MOUNT"/etc/fstab
		$ROOT_PART / $FS_FORMAT rw,noatime,nodiscard,errors=remount-ro 0 1
		EOF
		;;
	*)
		ROOT_PART=$(blkid | \
			awk -v VAR="${LOOP_BLOCK}p2" '{ \
			if ($1 ~ VAR) { \
				gsub("\"", ""); \
				print $2 \
			}}')

		EFI_PART=$(blkid | \
			awk -v VAR="${LOOP_BLOCK}p1" '{ \
			if ($1 ~ VAR) { \
				gsub("\"", ""); \
				print $2 \
			}}')

		cat <<-EOF > "$IMAGE_MOUNT"/etc/fstab
		$ROOT_PART / $FS_FORMAT rw,noatime,nodiscard,errors=remount-ro 0 1
		$EFI_PART /boot/efi vfat rw,noatime,umask=0077,errors=remount-ro 0 2
		EOF
		;;
esac

# Password to root (chroot passwd)
while true; do
	printf "[*] Enter your root's password: "
	read ROOT_PASSWORD

	if [ -z "$ROOT_PASSWORD" ]; then
		printf "[*] Empty passwords aren't allowed!\n"
		continue
	fi

	break
done

# Ask for an optional user
while true; do
	printf "[?] Do you wish a pre-created non-root user? Y/N "
	read -n1 ASK_OPTION
	printf "\n"

	case $ASK_OPTION in
		Y|y) # USERNAME
			break
			;;
		N|n)
			unset ASK_OPTION
			break
			;;
		*)
			continue
			;;
	esac
done

if [ -n $ASK_OPTION ]; then
	while true; do
		printf "[*] Enter an username: "
		read USERNAME

		if [[ ! $USERNAME =~ ^[a-z]+$ ]]; then
			printf "[E] Usernames with not lower-case caracters aren't allowed!\n"
			continue
		elif [ -z $USERNAME ]; then
			printf "[E] Empty usernames aren't allowed!\n"
			continue
		fi

		break
	done

	# PASSWORD
	while true; do 
		printf "[*] Enter a password: "
		read PASSWORD_USER
		
		if [ -z "$PASSWORD_USER" ]; then
			printf "[E] Empty passwords aren't allowed!\n"
			continue
		fi
		
		break
	done
		
	# PRIVILEGED ACESS
	while true; do
		printf "[?] Do you wish grant privileged access to %s? Y/N " "$USERNAME"
		read -n1 SUDO_OPTION
		printf "\n"
		
		case $SUDO_OPTION in 
			Y|y)
				run chroot "$IMAGE_MOUNT" /bin/sh -c "useradd -m $USERNAME" 

				# printf here
				printf "[*] Checking whether the system have sudo..."
				if ! run chroot "$IMAGE_MOUNT" /bin/sh -c 'command -v sudo' 2>&1; then
					printf "Failed!\n"

					while true; do
						if ping -c 1 $TEST_SERVER >/dev/null 2>&1; then
							printf "[+] Installing sudo..."
							run chroot "$IMAGE_MOUNT" /bin/sh -c 'apt-get install -y sudo'
						else
							sleep 0.3
							continue
						fi

						break
					done
				else
					printf "Ok!\n"
				fi

				# Checks whether sudo group is valid for default
				run chroot "$IMAGE_MOUNT" /bin/sh -c "usermod -aG sudo $USERNAME"

				break
				;;
			N|n)
				# printf here
				run chroot "$IMAGE_MOUNT" /bin/sh -c "useradd -m $USERNAME"

				break
				;;
			*)
				continue
				;;
		esac
	done
fi

# Setting the users
if [ -n "$ASK_OPTION" ]; then
	run chroot "$IMAGE_MOUNT" /bin/sh -c "/sbin/chpasswd" <<-EOF
	root:$ROOT_PASSWORD
	${USERNAME}:${PASSWORD_USER}
	EOF
else
	run chroot "$IMAGE_MOUNT" /bin/sh -c "/sbin/chpasswd" <<-EOF
	root:$ROOT_PASSWORD
	EOF
fi

# Bootloader
printf "[*] Checking GRUB...\n"
case "$LABEL_PART" in
	gpt_bios)
		if ! chroot "$IMAGE_MOUNT" /bin/sh -c "command -v grub-mkconfig" >/dev/null; then
			while true; do
				if ping -c 1 "$TEST_SERVER" &>/dev/null; then
					run chroot "$IMAGE_MOUNT" /bin/sh -c "apt-get install -y grub2"
					break
				fi

				sleep 0.3
			done

			printf "[*] Installing GRUB on disk..."
			run chroot "$IMAGE_MOUNT" grub-install --target i386-pc --recheck "$LOOP_BLOCK"
		fi

		run chroot "$IMAGE_MOUNT" grub-mkconfig -o /boot/grub/grub.cfg
		;;
	*)
		if ! chroot "$IMAGE_MOUNT" /bin/sh -c "command -v grub-mkconfig" >/dev/null; then
			while true; do
				if ping -c 1 "$TEST_SERVER" &>/dev/null; then
					run chroot "$IMAGE_MOUNT" /bin/sh -c "apt-get install -y grub-efi-amd64"
					break
				fi

				sleep 0.3
			done
		fi

		printf "[*] You must install the GRUB UEFI manually!\n"
		;;
esac


# Auto-umounting
if [ -n $UMOUNT_EXIT ]; then
	printf "[-] Umounting everything after all..."

	for i in ${IMAGE_MOUNT}/boot/efi ${IMAGE_MOUNT}; do
		mountpoint -q "$i" && \
			umount -R "$i"
	done

	printf "OK!\n" 
fi

printf "[*] Now, you can enjoy your system!\n"
