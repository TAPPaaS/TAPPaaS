#!/usr/bin/env bash
#
# TAPPaaS logging:logs — install (#770)
#
# A consumer's journal ships to Loki through a journal client (lib/log-shipping.sh):
# on NixOS the baseline's, which update-os.sh writes as /etc/nixos/tappaas-logging.nix
# while the consumer declares logging:logs and logging is deployed; on a Debian VM
# or a container, Alloy with the same pipeline, applied here (#903). This also
# reconciles the consumer's pinhole to the push receiver — which matters when
# logging arrives after the consumer.
#
# Usage: install-service.sh <consumer-module> [--dry-run]

. "$(dirname "${BASH_SOURCE[0]}")/_common.sh" "$@"

# shellcheck source=../../../tappaas-cicd/lib/log-shipping.sh
. "${LOG_SHIPPING_LIB:-${TAPPAAS_BIN:-/home/tappaas/bin}/log-shipping.sh}"
# Before the ✓ below: a consumer whose logs cannot reach logging fails here.
logs_reconcile_consumer_rules strict
case "$(log_shipping_syslog_kind "${CONSUMER}")" in
    opnsense) info "  ${GN}✓${CL} logging:logs: ${CONSUMER} ships its syslog to logging (:1514)" ;;
    node)     info "  ${GN}✓${CL} logging:logs: ${CONSUMER} ships its syslog to logging (rsyslog → :1515)" ;;
    *)        info "  ${GN}✓${CL} logging:logs: ${CONSUMER} ships its journal to logging (push receiver :3101)" ;;
esac
logs_sync_credentials
logs_apply_client
logs_apply_metrics
logs_apply_alerts
logs_nudge_collector
