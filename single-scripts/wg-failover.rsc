# wg-failover.rsc - standalone VPN failover, one or more WireGuard tunnels.
#
# Combines what used to be four separate router objects (wg-health,
# wg-routes-off, wg-routes-on, wg-flush-web) into one self-contained script.
# Not part of ROSHub - this is the production router's own manual scheme,
# kept separate on purpose. Run this on its own scheduler, e.g. every 20s:
#
#   /system scheduler add name=wg-failover interval=20s start-time=startup \
#     on-event="/system script run wg-failover"
#
# What it does, independently for every tunnel listed in
# $wgFailoverTunnels below:
#   - Pings a shared primary target through the tunnel; on failure, falls
#     back to a shared secondary target before concluding it's actually
#     down (same two targets for every tunnel - only the route comments to
#     toggle differ per tunnel).
#   - Down is immediate (first failed check disables that tunnel's VPN
#     routes) so traffic doesn't sit waiting on a dead tunnel.
#   - Up only happens after $wgFailoverRecoverAfter consecutive successful
#     checks in a row, to avoid flapping routes on a tunnel that's still
#     settling - but as a safety net, if pings succeed while routes stay
#     down for longer than $wgFailoverForceRecoverAfter, it recovers anyway
#     rather than wait forever for an unbroken streak that a
#     lingering-flaky connection might never produce.
#   - Toggles every route whose comment is listed for that tunnel (not just
#     one - the production setup splits general VPN traffic and VPN DNS
#     into two separately routed tables, each with its own route/comment).
#   - After any route toggle for a tunnel, flushes existing web connections
#     (TCP 80/443, UDP 443) that aren't already going out a VPN-sourced
#     address, so browsers/apps reconnect via the new path immediately
#     instead of waiting on their own timeouts.
#
# Each tunnel's ok-count/down-since state is tracked separately (keyed by
# its name in $wgFailoverState), so one tunnel going down and recovering
# never affects any other's counters.
#
# Global functions (wgFailover*) are used instead of RouterOS's usual
# nested-:local-closure style so each piece can call another without having
# to pass it around as a parameter - simpler to read for a script this size,
# and avoids relying on passing a script block itself as a named argument
# (untested here, so not worth risking on a production router).

# ---- configuration ------------------------------------------------------
# Comma-separated tunnel names to watch - add a second by just adding its
# name here, no second script/scheduler needed. For each name "wgN", the
# routes it toggles are found by comment, built automatically as
# "ROUTE: vpn table via wgN" and "ROUTE: vpndns table via wgN" - the exact
# naming this router's routes already use, so a tunnel is added by naming
# it here, not by also spelling out its route comments separately.
:global wgFailoverTunnels "wg2"
# Same ping targets for every tunnel above.

:global wgFailoverPingPrimary "149.112.112.112"
:global wgFailoverPingSecondary "1.0.0.1"
:global wgFailoverPingCount 3
:global wgFailoverPingInterval "300ms"
:global wgFailoverRecoverAfter 3
:global wgFailoverForceRecoverAfter 300
:global wgFailoverNoVpnSrcList "no-vpn-src"

# ---- state (survives across scheduler ticks, not across a reboot) -----
# Keyed by tunnel name - {"ok-count"=...; "down-since"=...} per tunnel, kept
# separate so one tunnel's counters never affect another's.
:global wgFailoverState
:if ([:typeof $wgFailoverState] = "nothing") do={ :set wgFailoverState [:toarray ""] }

# Flushes web connections not already sourced from a known-VPN address, so
# existing connections re-route immediately instead of waiting out their
# own timeout. Shared by every tunnel - it only looks at live connections
# and the no-vpn-src list, nothing tunnel-specific.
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

# Disables every route in $routeComments for $tunnelName (a VPN-down
# reaction) and flushes web connections so traffic re-routes onto the
# direct path. args: tunnelName, routeComments
:global wgFailoverRoutesOff do={
  :global wgFailoverFlushWeb
  :foreach c in=$routeComments do={
    :if ([/ip route get [find where comment=$c] disabled] = false) do={
      /ip route disable [find where comment=$c]
    }
  }
  :log warning ("wg-failover: " . $tunnelName . " down - routes disabled, traffic going direct")
  [$wgFailoverFlushWeb]
}

# Enables every route in $routeComments for $tunnelName (a VPN-recovered
# reaction) and flushes web connections so traffic re-routes back onto the
# VPN path. args: tunnelName, routeComments
:global wgFailoverRoutesOn do={
  :global wgFailoverFlushWeb
  :foreach c in=$routeComments do={
    :if ([/ip route get [find where comment=$c] disabled] = true) do={
      /ip route enable [find where comment=$c]
    }
  }
  :log info ("wg-failover: " . $tunnelName . " recovered - routes re-enabled")
  [$wgFailoverFlushWeb]
}

# ---- health check, once per configured tunnel ---------------------------
:foreach tunnelName in=[:toarray $wgFailoverTunnels] do={
  :local routeComments {("ROUTE: vpn table via " . $tunnelName); ("ROUTE: vpndns table via " . $tunnelName)}
  :local st ($wgFailoverState->$tunnelName)
  :if ([:typeof $st] = "nothing") do={
    :set st [:toarray ""]
    :set ($st->"ok-count") 0
    :set ($st->"down-since") 0
  }

  :local got [/ping $wgFailoverPingPrimary count=$wgFailoverPingCount interval=$wgFailoverPingInterval]
  :if ($got = 0) do={ :set got [/ping $wgFailoverPingSecondary count=$wgFailoverPingCount interval=$wgFailoverPingInterval] }

  # "Off" is read from the first comment's route - all routes in the list
  # are always kept in lock-step by wgFailoverRoutesOff/On, so any one of
  # them reflects this tunnel's current state.
  :local off [/ip route get [find where comment=($routeComments->0)] disabled]
  :local nowUptime [:tonum [/system resource get uptime]]

  :if ($got > 0) do={
    :if ($off) do={
      :set ($st->"ok-count") (($st->"ok-count") + 1)
      :local downTooLong ((($st->"down-since") > 0) && ($nowUptime - ($st->"down-since")) >= $wgFailoverForceRecoverAfter)
      :if ((($st->"ok-count") >= $wgFailoverRecoverAfter) || $downTooLong) do={
        :set ($st->"ok-count") 0
        :set ($st->"down-since") 0
        :if ($downTooLong) do={
          :log warning ("wg-failover: forcing recovery for " . $tunnelName . " after prolonged down despite ok pings (safety net)")
        }
        [$wgFailoverRoutesOn tunnelName=$tunnelName routeComments=$routeComments]
      }
    } else={
      :set ($st->"ok-count") 0
    }
  } else={
    :set ($st->"ok-count") 0
    :if (!$off) do={
      :set ($st->"down-since") $nowUptime
      [$wgFailoverRoutesOff tunnelName=$tunnelName routeComments=$routeComments]
    }
  }

  :set ($wgFailoverState->$tunnelName) $st
}
