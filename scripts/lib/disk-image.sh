# Shared disk-image helpers for the release scripts. Source this file; it is
# compatible with the macOS system bash 3.2.

# Detaches the image mounted at MOUNT_POINT, retrying once with -force.
# Prints an error naming the mount point and returns 1 if it stays attached.
detach_disk_image() {
	local mount_point="$1"
	if hdiutil detach "$mount_point" >/dev/null; then
		return 0
	fi
	echo "warning: could not detach $mount_point; retrying with -force" >&2
	if hdiutil detach "$mount_point" -force >/dev/null; then
		return 0
	fi
	echo "error: the disk image is still attached at $mount_point; detach it manually with: hdiutil detach -force \"$mount_point\"" >&2
	return 1
}

# Use as the whole EXIT trap:
#   trap 'cleanup_disk_image_and_exit "$?" "$MOUNTED" "$MOUNT_POINT" "$WORK_DIR"' EXIT
# Detaches the image when MOUNTED is 1, then removes WORK_PATH. If the image
# stays attached, WORK_PATH (which contains the mount point) is kept and a
# successful exit status becomes 1.
cleanup_disk_image_and_exit() {
	local status="$1" mounted="$2" mount_point="$3" work_path="$4"
	if [[ "$mounted" -eq 1 ]] && ! detach_disk_image "$mount_point"; then
		echo "error: kept $work_path because it contains the attached image; remove it after detaching" >&2
		[[ "$status" -ne 0 ]] || status=1
		exit "$status"
	fi
	rm -rf "$work_path"
	exit "$status"
}
