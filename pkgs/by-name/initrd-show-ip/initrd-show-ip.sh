# Wait for network to be ready
sleep 1

# Get the current IP address
IP=$(ip route get 1.1.1.1 2> /dev/null | head -1 | cut -d' ' -f7 || echo "unknown")

# Display with message (can be customized via environment variable)
MESSAGE="${IP_DISPLAY_MESSAGE:-🌐 Current IP Address}"

echo ""
echo "$MESSAGE: $IP"
echo "   Use this IP to connect: ssh root@$IP"
echo ""
