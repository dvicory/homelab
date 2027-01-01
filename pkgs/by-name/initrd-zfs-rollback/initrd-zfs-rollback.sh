# Get pool name from environment variable
POOL_NAME="${INITRD_POOL_NAME:-rpool}"

# Rollback to blank snapshot for impermanence
echo "Performing ZFS rollback for impermanence..."
if zfs list -t snapshot "$POOL_NAME/local/root@blank" > /dev/null 2>&1; then
  echo "Rolling back $POOL_NAME/local/root to blank snapshot..."
  zfs rollback -r "$POOL_NAME/local/root@blank"
  echo "ZFS rollback completed"
else
  echo "Warning: No blank snapshot found at $POOL_NAME/local/root@blank"
fi
