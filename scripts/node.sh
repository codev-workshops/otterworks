#!/usr/bin/env bash
set -euo pipefail

region="${AWS_REGION:-us-east-1}"

case "${1:-}" in
  start|stop|status|session|tunnel) ;;
  *) printf 'Usage: %s start|stop|status|session|tunnel\n' "$0" >&2; exit 2 ;;
esac
if [ "$#" -gt 1 ] && { [ "$#" -ne 2 ] || [ "$1" != stop ] || [[ "$2" != --no-wait && "$2" != --dry-run ]]; }; then
  printf 'Only stop accepts --no-wait or --dry-run.\n' >&2
  exit 2
fi

ids="$(aws ec2 describe-instances --region "$region" \
  --filters 'Name=tag:Name,Values=otterworks-dev-k3s' 'Name=tag:Project,Values=otterworks' \
    'Name=tag:Layer,Values=k3s' 'Name=instance-state-name,Values=pending,running,stopping,stopped' \
  --query 'Reservations[].Instances[].InstanceId' --output text)"
if [[ ! "$ids" =~ ^i-[[:xdigit:]]+$ ]]; then
  printf 'Expected exactly one OtterWorks k3s node in %s; found: %s\n' "$region" "$ids" >&2
  exit 1
fi
id="$ids"

case "$1" in
  start)
    aws ec2 start-instances --region "$region" --instance-ids "$id" >/dev/null
    aws ec2 wait instance-running --region "$region" --instance-ids "$id"
    ;;
  stop)
    if [ "${2:-}" = --dry-run ]; then
      result="$(aws ec2 stop-instances --region "$region" --instance-ids "$id" --dry-run 2>&1)" || {
        if [[ "$result" == *"(DryRunOperation)"* ]]; then
          printf 'EC2 dry run authorized to stop %s\n' "$id"
          exit 0
        fi
        printf '%s\n' "$result" >&2
        exit 1
      }
      exit 1
    fi
    aws ec2 stop-instances --region "$region" --instance-ids "$id" >/dev/null
    [ "${2:-}" != --no-wait ] || exit 0
    aws ec2 wait instance-stopped --region "$region" --instance-ids "$id"
    ;;
  session)
    exec aws ssm start-session --region "$region" --target "$id"
    ;;
  tunnel)
    exec aws ssm start-session --region "$region" --target "$id" \
      --document-name AWS-StartPortForwardingSession \
      --parameters '{"portNumber":["6443"],"localPortNumber":["6443"]}'
    ;;
esac

aws ec2 describe-instances --region "$region" --instance-ids "$id" \
  --query 'Reservations[].Instances[].{InstanceId:InstanceId,State:State.Name,PublicIp:PublicIpAddress}' --output table
