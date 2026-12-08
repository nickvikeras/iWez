#!/bin/bash
# usage: scripts/m1-exercise-check.sh --log APP_LOG --mux SAMPLES --keys-text FILE --keys-pane ID [--ipad]
# Checks one run of the app's scripted M1 exercise (`-iwez.exercise m1`, DESIGN §6.6, §7.3, §7.10,
# §10.4) against a throwaway mux, from files only (it runs nothing):
#   APP_LOG    the launch's log: its `IWEZ exercise …` lines (start, step, pause, pause-ack, done).
#   SAMPLES    the mux while the exercise ran: `sample <unix_ms> list <json>` and `sample <unix_ms>
#              clients <json>` lines (`wezterm cli list --format json`, `list-clients --format
#              json`, one line each; scripts/throwaway.sh and scripts/remote-throwaway.sh `query
#              sample`), the first taken before the exercise's first action, then one `final …
#              list` and one `final … clients` line taken after `exercise done` while the app was
#              still connected (`query final`).
#   FILE       `wezterm cli get-text --start-line -3500` of the keys pane (fixtures/keys.pl with
#              bracketed paste on: one `k<hex> …` line per byte received).
#   ID         the keys pane, the pane the exercise opened.
# Checks (one `PASS|FAIL <name> <detail>` line each):
#   exercise/start, step/<step> (each of the 19 steps logged once, ok=yes, in order; the type-text
#   line says keys=14 pastes=1 deletes=1, paste-short asked=no, paste-long-confirm asked=yes
#   confirmed=yes, key-row-once docked=yes, and copy-sheet visible=<n ≥ 1> last=200 wanted=200
#   requests=<n ≥ 1> complete=yes: the sheet's "Copy visible" and its "Copy last 200 lines" after
#   fetching scrollback), exercise/pauses (keyboard-up paste-confirm
#   accessory-docked key-row composer copy-sheet actions-menu, and split-view with --ipad, each
#   logged with its ms= timeout and acknowledged:
#   its `exercise pause-ack` line says acked=yes, so the session script's screenshot was taken
#   while the app held that state), exercise/done (ok=yes steps=19 failed=0);
#   mux/new-tab (exactly one new tab in the keys pane's window and workspace), mux/rename-tab (that
#   tab titled m1-renamed-tab), mux/split-right and mux/split-down (exactly one new pane right of,
#   and one below, the keys pane in its tab), mux/new-workspace (exactly one new pane in a new
#   window of workspace m1ex or m1ex-renamed), mux/rename-workspace (its workspace is m1ex-renamed
#   at the end and no m1ex workspace is left), mux/show-on-desktop (the keys pane is its tab's
#   active pane in a sample that still lists the split-down pane, which only SetFocusedPane
#   explains: each split activates its new pane), mux/close-pane (the split-down pane is gone),
#   mux/close-tab (the new tab is gone), mux/clients (at the end an iWez client is registered, and
#   in no sample has an iWez client a focused pane: §4.3 "Show on desktop"). Ids a step line
#   carries (pane=, tab=, window=; `-` where the mux named none) must agree with what the mux shows;
#   keys/bytes: the keys pane received exactly
#     "echo m1-typed", ESC[200~ " m1-dictated " ESC[201~ (the soft keyboard's multi-scalar insert),
#     DEL (7f, its deleteBackward), CR, ESC[200~ m1-paste-short ESC[201~, ESC[200~ m1-paste-long-1 …
#     m1-paste-long-8 ESC[201~ (lines separated by LF, CR or CR LF), "1",
#     ESC[200~ m1-composer-insert ESC[201~, ESC[200~ m1-composer-send ESC[201~ CR, Ctrl-U (15),
#     Up (1b5b41, or 1b4f41 in cursor-key mode), Option-b (1b62)
#   and nothing else.
# Exit 0 iff every check passed; 1 when one failed; 2 on usage or unreadable input.
set -uo pipefail
usage() { sed -n '2p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
LOG= MUX= KEYS_TEXT= KEYS_PANE= IPAD=0
while [ $# -gt 0 ]; do
  case $1 in
    --log) [ $# -ge 2 ] || usage; LOG=$2; shift 2 ;;
    --mux) [ $# -ge 2 ] || usage; MUX=$2; shift 2 ;;
    --keys-text) [ $# -ge 2 ] || usage; KEYS_TEXT=$2; shift 2 ;;
    --keys-pane) [ $# -ge 2 ] || usage; KEYS_PANE=$2; shift 2 ;;
    --ipad) IPAD=1; shift ;;
    *) usage ;;
  esac
done
[ -n "$LOG" ] && [ -n "$MUX" ] && [ -n "$KEYS_TEXT" ] && [[ $KEYS_PANE =~ ^[0-9]+$ ]] || usage
for f in "$LOG" "$MUX" "$KEYS_TEXT"; do [ -r "$f" ] || { echo "m1-exercise-check: cannot read $f" >&2; exit 2; }; done

IPAD=$IPAD KEYS_PANE=$KEYS_PANE exec /usr/bin/perl -MJSON::PP -e '
use strict; use warnings;
my ($log, $mux, $keys_text) = @ARGV;
my $K = $ENV{KEYS_PANE};
my $fails = 0;
sub verdict { my ($ok, $name, $detail) = @_; print(($ok ? "PASS" : "FAIL"), " $name $detail\n"); $fails++ unless $ok; }
sub slurp { my ($f) = @_; open my $h, "<", $f or die "m1-exercise-check: $f: $!\n"; local $/; my $t = <$h>; $t }
sub fields { my ($s) = @_; my %f; for (split / /, $s) { $f{$1} = $2 if /^([A-Za-z_]+)=(.*)$/ } %f }

# ---- the app log
my @STEPS = qw(arm type-text paste-short paste-long-confirm key-row-once composer-insert composer-send
  hardware-keys copy-sheet disarm new-tab split-right split-down rename-tab new-workspace
  rename-workspace show-on-desktop close-pane close-tab);
my @PAUSES = qw(keyboard-up paste-confirm accessory-docked key-row composer copy-sheet actions-menu);
push @PAUSES, "split-view" if $ENV{IPAD};
my (@start, %step_lines, @step_order, %pauses, %acks, @done, @refused, @other);
open my $lh, "<", $log or die "m1-exercise-check: $log: $!\n";
while (my $line = <$lh>) {
  chomp $line;
  next unless $line =~ / IWEZ (exercise (\S+).*)$/;
  my ($event, $kind) = ($1, $2);
  if ($kind eq "start") { push @start, $event }
  elsif ($kind =~ /^step=(.+)$/) { push @{ $step_lines{$1} }, $event; push @step_order, $1 }
  elsif ($kind eq "pause") { my %f = fields($event); push @{ $pauses{$f{state} // "?"} }, $event }
  elsif ($kind eq "pause-ack") { my %f = fields($event); push @{ $acks{$f{state} // "?"} }, $event }
  elsif ($kind eq "done") { push @done, $event }
  elsif ($kind eq "refused") { push @refused, $event }
}
close $lh;
my %sf; # step name -> fields of its line
if (@start == 1) {
  my %f = fields($start[0]);
  verdict(($f{name} // "") eq "m1" && ($f{pane} // "") eq $K, "exercise/start", "$start[0] (want name=m1 pane=$K)");
} else {
  verdict(0, "exercise/start", scalar(@start) . " start lines" . (@refused ? "; $refused[0]" : ""));
}
# Detail fields a step line must carry, beyond ok=yes; ">0" wants a positive integer.
my %STEP_DETAIL = (
  "type-text" => { keys => 14, pastes => 1, deletes => 1 },
  "paste-short" => { asked => "no" },
  "paste-long-confirm" => { asked => "yes", confirmed => "yes" },
  "key-row-once" => { docked => "yes" },
  "copy-sheet" => { visible => ">0", last => 200, wanted => 200, requests => ">0", complete => "yes" },
);
sub detail_off { my ($have, $want) = @_; $want eq ">0" ? $have !~ /^[1-9][0-9]*$/ : $have ne $want }
for my $s (@STEPS) {
  my $lines = $step_lines{$s} // [];
  if (@$lines != 1) { verdict(0, "step/$s", scalar(@$lines) . " lines for this step"); next }
  my %f = fields($lines->[0]);
  $sf{$s} = \%f;
  my $want = $STEP_DETAIL{$s} // {};
  my @off = map { "$_=" . ($f{$_} // "(none)") . " (want $want->{$_})" }
    grep { detail_off($f{$_} // "", $want->{$_}) } sort keys %$want;
  verdict(($f{ok} // "") eq "yes" && !@off, "step/$s", $lines->[0] . (@off ? "; @off" : ""));
}
my %known = map { $_ => 1 } @STEPS;
my @seen = grep { $known{$_} } @step_order;
my @unknown = grep { !$known{$_} } @step_order;
verdict("@seen" eq "@STEPS" && !@unknown, "exercise/order",
  "logged: @step_order" . ("@seen" eq "@STEPS" ? "" : " (want: @STEPS)"));
my @missing = grep { !$pauses{$_} || !grep { / ms=[1-9][0-9]*$/ } @{ $pauses{$_} } } @PAUSES;
my @unacked = grep { $pauses{$_} && !grep { / acked=yes$/ } @{ $acks{$_} // [] } } @PAUSES;
my @extra = grep { my $p = $_; !grep { $_ eq $p } @PAUSES } sort keys %pauses;
verdict(!@missing && !@unacked, "exercise/pauses", "want @PAUSES, each acknowledged"
  . (@missing ? "; missing: @missing" : "; all logged") . (@unacked ? "; not acknowledged: @unacked" : "")
  . (@extra ? "; also: @extra" : ""));
if (@done == 1) {
  my %f = fields($done[0]);
  verdict(($f{ok} // "") eq "yes" && ($f{steps} // "") eq scalar(@STEPS) && ($f{failed} // "") eq "0", "exercise/done", $done[0]);
} else {
  verdict(0, "exercise/done", scalar(@done) . " done lines" . (@refused ? "; $refused[0]" : ""));
}

# ---- the mux samples
my (@lists, @clients, $final_list, $final_clients);
open my $mh, "<", $mux or die "m1-exercise-check: $mux: $!\n";
while (my $line = <$mh>) {
  chomp $line;
  next unless $line =~ /^(sample|final) (\d+) (list|clients) (.*)$/;
  my ($tag, $ms, $what, $json) = ($1, $2, $3, $4);
  next if $json eq "null";
  my $v = eval { decode_json($json) };
  next unless ref $v eq "ARRAY";
  if ($what eq "list") { push @lists, $v; $final_list = $v if $tag eq "final" }
  else { push @clients, $v; $final_clients = $v if $tag eq "final" }
}
close $mh;
sub pane_in { my ($l, $id) = @_; for (@$l) { return $_ if $_->{pane_id} == $id } undef }
my $base = $lists[0];
my $base_k = $base ? pane_in($base, $K) : undef;
if (!$base_k || !$final_list || !$final_clients) {
  verdict(0, "mux/samples", scalar(@lists) . " list samples; " . ($base_k ? "" : "the keys pane $K is not in the first; ")
    . ($final_list && $final_clients ? "" : "no final list/clients"));
} else {
  my ($KW, $KT, $KWS) = ($base_k->{window_id}, $base_k->{tab_id}, $base_k->{workspace});
  verdict(1, "mux/samples", scalar(@lists) . " list samples; keys pane $K in window $KW tab $KT workspace $KWS");
  my %base_pane = map { $_->{pane_id} => 1 } @$base;
  my %base_tab = map { $_->{tab_id} => 1 } @$base;
  # first sight of every new pane, with the keys pane in that same sample
  my (%first, %first_k, %ever);
  for my $l (@lists) {
    my $k = pane_in($l, $K);
    for my $p (@$l) {
      push @{ $ever{$p->{pane_id}} }, $p;
      next if $base_pane{$p->{pane_id}} || $first{$p->{pane_id}};
      $first{$p->{pane_id}} = $p; $first_k{$p->{pane_id}} = $k;
    }
  }
  my @new = sort { $a <=> $b } keys %first;
  sub ids_agree {
    my ($step, %want) = @_;
    my $f = $sf{$step} or return "";
    my @bad = map { "$_=$f->{$_} (mux: $want{$_})" }
      grep { defined $f->{$_} && $f->{$_} ne "-" && defined $want{$_} && $f->{$_} ne $want{$_} } sort keys %want;
    @bad ? " step line disagrees: @bad" : "";
  }
  my $final_has = sub { my ($pred) = @_; scalar grep { $pred->($_) } @$final_list };

  # new tab (and its rename and close)
  my @tab_panes = grep { $first{$_}{window_id} == $KW && $first{$_}{tab_id} != $KT && !$base_tab{$first{$_}{tab_id}} } @new;
  my %new_tabs = map { $first{$_}{tab_id} => $_ } @tab_panes;
  if (keys %new_tabs == 1) {
    my ($NT) = keys %new_tabs; my $NP = $new_tabs{$NT}; my $p = $first{$NP};
    my $bad = ids_agree("new-tab", tab => $NT, pane => $NP, window => $KW);
    verdict($p->{workspace} eq $KWS && !$bad, "mux/new-tab", "tab $NT (pane $NP) in window $KW, workspace $p->{workspace}$bad");
    my ($renamed) = grep { $_->{tab_id} == $NT && ($_->{tab_title} // "") eq "m1-renamed-tab" } map { @$_ } values %ever;
    $bad = ids_agree("rename-tab", tab => $NT);
    verdict($renamed && !$bad, "mux/rename-tab", ($renamed ? "tab $NT titled m1-renamed-tab" : "tab $NT never titled m1-renamed-tab in a sample") . $bad);
    my $left = $final_has->(sub { $_[0]{tab_id} == $NT });
    $bad = ids_agree("close-tab", tab => $NT);
    verdict(!$left && !$bad, "mux/close-tab", ($left ? "tab $NT still has $left pane(s) at the end" : "tab $NT gone at the end") . $bad);
  } else {
    my $d = "want one new tab in window $KW, saw tabs: " . join(",", sort keys %new_tabs);
    verdict(0, "mux/new-tab", $d); verdict(0, "mux/rename-tab", $d); verdict(0, "mux/close-tab", $d);
  }

  # splits of the keys pane
  my @in_tab = grep { $first{$_}{tab_id} == $KT && $first_k{$_} } @new;
  my @right = grep { $first{$_}{left_col} > $first_k{$_}{left_col} && $first{$_}{top_row} == $first_k{$_}{top_row} } @in_tab;
  my @down = grep { $first{$_}{top_row} > $first_k{$_}{top_row} && $first{$_}{left_col} == $first_k{$_}{left_col} } @in_tab;
  if (@right == 1) {
    my $R = $right[0]; my $end = pane_in($final_list, $R);
    my $bad = ids_agree("split-right", pane => $R);
    verdict($end && $end->{tab_id} == $KT && !$bad, "mux/split-right",
      "pane $R right of $K in tab $KT" . ($end ? ", still there at the end" : ", but gone at the end") . $bad);
  } else {
    verdict(0, "mux/split-right", "want one new pane right of $K in tab $KT, saw: @right (new in the tab: @in_tab)");
  }
  if (@down == 1) {
    my $B = $down[0];
    my $bad = ids_agree("split-down", pane => $B);
    verdict(!$bad, "mux/split-down", "pane $B below $K in tab $KT$bad");
    my $end = pane_in($final_list, $B);
    $bad = ids_agree("close-pane", pane => $B);
    verdict(!$end && !$bad, "mux/close-pane", ($end ? "pane $B still there at the end" : "pane $B gone at the end") . $bad);
    # show on desktop: a split makes its new pane active, so the keys pane is active again while
    # the split-down pane is still there only through SetFocusedPane (close-pane makes it active
    # anyway once that pane is gone)
    my $shown = grep { my $k = pane_in($_, $K); $k && $k->{is_active} && pane_in($_, $B) } @lists;
    my $was_inactive = grep { my $k = pane_in($_, $K); $k && !$k->{is_active} } @lists;
    $bad = ids_agree("show-on-desktop", pane => $K);
    verdict($shown && $was_inactive && !$bad, "mux/show-on-desktop",
      "keys pane $K active in $shown sample(s) that still list pane $B; inactive in $was_inactive sample(s)$bad");
  } else {
    my $d = "want one new pane below $K in tab $KT, saw: @down (new in the tab: @in_tab)";
    verdict(0, "mux/split-down", $d); verdict(0, "mux/close-pane", $d); verdict(0, "mux/show-on-desktop", $d);
  }

  # new workspace, renamed
  my %base_window = map { $_->{window_id} => 1 } @$base;
  my @ws = grep { !$base_window{$first{$_}{window_id}} && grep { $_->{workspace} =~ /^(m1ex|m1ex-renamed)$/ } @{ $ever{$_} } } @new;
  if (@ws == 1) {
    my $WP = $ws[0]; my $WW = $first{$WP}{window_id}; my $end = pane_in($final_list, $WP);
    my @names = do { my %s; grep { !$s{$_}++ } map { $_->{workspace} } @{ $ever{$WP} } };
    my $bad = ids_agree("new-workspace", pane => $WP, window => $WW);
    verdict(!$bad, "mux/new-workspace", "pane $WP in new window $WW; workspace names seen: @names$bad");
    my $stale = $final_has->(sub { $_[0]{workspace} eq "m1ex" });
    verdict($end && $end->{workspace} eq "m1ex-renamed" && !$stale, "mux/rename-workspace",
      "at the end pane $WP is in workspace " . ($end ? $end->{workspace} : "(gone)") . "; panes left in m1ex: $stale");
  } else {
    my $d = "want one new pane in a new window of workspace m1ex/m1ex-renamed, saw: @ws";
    verdict(0, "mux/new-workspace", $d); verdict(0, "mux/rename-workspace", $d);
  }

  # clients: an iWez client registered, never with a focused pane
  my @iwez_end = grep { ($_->{hostname} // "") =~ /^iWez/ } @$final_clients;
  my @focused = grep { defined $_->{focused_pane_id} } grep { ($_->{hostname} // "") =~ /^iWez/ } map { @$_ } @clients;
  verdict(@iwez_end >= 1 && !@focused, "mux/clients",
    scalar(@iwez_end) . " iWez client(s) at the end (" . join(", ", map { "$_->{hostname} pid $_->{pid}" } @iwez_end)
    . "); iWez client samples with a focused pane: " . scalar(@focused)
    . (@focused ? " (focused_pane_id $focused[0]{focused_pane_id})" : "") . " of " . scalar(@clients) . " samples");
}

# ---- the keys pane
my $bytes = join "", map { /^k([0-9a-f]{2})\b/ ? chr(hex $1) : () } split /\n/, slurp($keys_text);
my ($bo, $bc, $nl) = ("\e\\[200~", "\e\\[201~", "(?:\r\n|\n|\r)");
my $long = join $nl, map { "m1-paste-long-$_" } 1 .. 8;
my $want = qr/^echo m1-typed${bo} m1-dictated ${bc}\x7f\r${bo}m1-paste-short${bc}${bo}${long}${bc}1${bo}m1-composer-insert${bc}${bo}m1-composer-send${bc}\r\x15\e[\[O]A\eb\z/;
my $hex = unpack "H*", $bytes;
if ($bytes =~ $want) {
  verdict(1, "keys/bytes", length($bytes) . " bytes as expected: $hex");
} else {
  verdict(0, "keys/bytes", length($bytes) . " bytes, not the expected sequence: $hex");
}
exit($fails ? 1 : 0);
' "$LOG" "$MUX" "$KEYS_TEXT"
