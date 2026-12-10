# wg-failover.rsc - standalone VPN failover for the wg2 WireGuard tunnel.
#
# Combines what used to be four separate router objects (wg-health,
# wg-routes-off, wg-routes-on, wg-flush-web) into one self-contained script.
# Not part of ROSHub - this is the production router's own manual scheme,
# kept separate on purpose. Run this on its own scheduler, e.g. every 20s:
#
#   /system scheduler add name=wg-failover interval=20s start-time=startup \
#     on-event="/system script run wg-failover"
#
# What it does:
#   - Pings a primary target through the tunnel; on failure, falls back to a
#     secondary target before concluding the tunnel is actually down.
#   - Down is immediate (first failed check disables the VPN routes) so
#     traffic doesn't sit waiting on a dead tunnel.
#   - Up only happens after $wgRecoverAfter consecutive successful checks in
#     a row, to avoid flapping routes on a tunnel that's still settling - but
#     as a safety net, if pings succeed while routes stay down for longer
#     than $wgFailoverForceRecoverAfter, it recovers anyway rather than wait
#     forever for an unbroken streak that a lingering-flaky connection might
#     never produce.
#   - Toggles every route whose comment is in $wgRouteComments (not just
#     one - the production setup splits general VPN traffic and VPN DNS
#     into two separately routed tables, each with its own route/comment).
#   - After any route toggle, flushes existing web connections (TCP 80/443,
#     UDP 443) that aren't already going out a VPN-sourced address, so
#     browsers/apps reconnect via the new path immediately instead of
#     waiting on their own timeouts.
#
# Global functions (wgFailover*) are used instead of RouterOS's usual
# nested-:local-closure style so each piece can call another without having
# to pass it around as a parameter - simpler to read for a script this size,
# and avoids relying on passing a script block itself as a named argument
# (untested here, so not worth risking on a production router).

# ---- configuration ----------------------------------------------------
:global wgFailoverPingPrimary "149.112.112.112"
:global wgFailoverPingSecondary "1.0.0.1"
:global wgFailoverPingCount 3
:global wgFailoverPingInterval "300ms"
:global wgFailoverRecoverAfter 3
:global wgFailoverForceRecoverAfter 300
:global wgFailoverRouteComments {"ROUTE: vpn table via wg2"; "ROUTE: vpndns table via wg2"}
:global wgFailoverNoVpnSrcList "no-vpn-src"

# ---- state (survives across scheduler ticks, not across a reboot) -----
:global wgFailoverOkCount
:if ([:typeof $wgFailoverOkCount] != "num") do={ :set wgFailoverOkCount 0 }
# 0 means "not currently down" - set the moment routes get disabled, cleared
# the moment they're re-enabled (by either path).
:global wgFailoverDownSince
:if ([:typeof $wgFailoverDownSince] != "num") do={ :set wgFailoverDownSince 0 }

# Flushes web connections not already sourced from a known-VPN address, so
# existing connections re-route immediately instead of waiting out their
# own timeout.
:global wgFailoverFlushWeb do={
  :global wgFailoverNoVpnSrcList
  :local n 0
  :local matches [/ip firewall connection find where ((protocol="tcp" and (dst-port=443 or dst-port=80)) or (protocol="udp" and dst-port=443)) and !(dst-address in 10.0.0.0/8)]
  :foreach c in=$matches do={
    :do {
      :local src [/ip firewall connection get $c src-address]
      :if ([:len [/ip firewall address-list find where list=$wgFailoverNoVpnSrcList and address=$src]] = 0) do={
        /ip firewall connection remove $c
        :set n ($n + 1)
      }
    } on-error={ }
  }
  :log info ("wg-failover: flushed " . $n . " web connection(s)")
}

# Disables every route in $wgFailoverRouteComments (a VPN-down reaction) and
# flushes web connections so traffic re-routes onto the direct path.
:global wgFailoverRoutesOff do={
  :global wgFailoverRouteComments
  :global wgFailoverFlushWeb
  :foreach c in=$wgFailoverRouteComments do={
    :if ([/ip route get [find where comment=$c] disabled] = false) do={
      /ip route disable [find where comment=$c]
    }
  }
  :log warning "wg-failover: VPN down - routes disabled, traffic going direct"
  [$wgFailoverFlushWeb]
}

# Enables every route in $wgFailoverRouteComments (a VPN-recovered reaction)
# and flushes web connections so traffic re-routes back onto the VPN path.
:global wgFailoverRoutesOn do={
  :global wgFailoverRouteComments
  :global wgFailoverFlushWeb
  :foreach c in=$wgFailoverRouteComments do={
    :if ([/ip route get [find where comment=$c] disabled] = true) do={
      /ip route enable [find where comment=$c]
    }
  }
  :log info "wg-failover: VPN recovered - routes re-enabled"
  [$wgFailoverFlushWeb]
}

# ---- health check -------------------------------------------------------
:local got [/ping $wgFailoverPingPrimary count=$wgFailoverPingCount interval=$wgFailoverPingInterval]
:if ($got = 0) do={ :set got [/ping $wgFailoverPingSecondary count=$wgFailoverPingCount interval=$wgFailoverPingInterval] }

# "Off" is read from the first comment's route - all routes in the list are
# always kept in lock-step by wgFailoverRoutesOff/On, so any one of them
# reflects the group's current state.
:local off [/ip route get [find where comment=($wgFailoverRouteComments->0)] disabled]
:local nowUptime [:tonum [/system resource get uptime]]

:if ($got > 0) do={
  :if ($off) do={
    :set wgFailoverOkCount ($wgFailoverOkCount + 1)
    :local downTooLong ($wgFailoverDownSince > 0 && ($nowUptime - $wgFailoverDownSince) >= $wgFailoverForceRecoverAfter)
    :if ($wgFailoverOkCount >= $wgFailoverRecoverAfter || $downTooLong) do={
      :set wgFailoverOkCount 0
      :set wgFailoverDownSince 0
      :if ($downTooLong) do={
        :log warning "wg-failover: forcing recovery after prolonged down despite ok pings (safety net)"
      }
      [$wgFailoverRoutesOn]
    }
  } else={
    :set wgFailoverOkCount 0
  }
} else={
  :set wgFailoverOkCount 0
  :if (!$off) do={
    :set wgFailoverDownSince $nowUptime
    [$wgFailoverRoutesOff]
  }
}
