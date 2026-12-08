#!/bin/bash
# usage: scripts/m2-exercise-check.sh --device pad|phone [--window-mode any|concurrent] --log APP_LOG --mux SAMPLES --keys-text FILE --mouse-text FILE --trace TRACE --keys-pane ID --text-pane ID
# Checks one run of the app's scripted M2 exercise (`-iwez.exercise m2`, DESIGN §4.3, §6.5, §7.3,
# §7.5, §7.7, §7.11, §10.5) against a throwaway mux, from files only (it runs nothing):
#   APP_LOG    the launch's log: its `IWEZ exercise …` lines (start, step, pause, pause-ack, done).
#   SAMPLES    the mux: `sample|final <unix_ms> list <json>` and `… clients <json>` lines
#              (`query sample` / `query final` of scripts/throwaway.sh or scripts/remote-throwaway.sh);
#              the last list line is the mux's layout, every clients line is checked.
#   FILE       --keys-text: `wezterm cli get-text --start-line -3500` of the keys pane
#              (fixtures/keys.pl with bracketed paste on: one `k<hex> …` line per byte received);
#              --mouse-text: the same of the mouse pane (fixtures/mouse.pl, the same line format).
#   TRACE      the launch's PDU trace (the app's pdu_trace_path, `<unix_ms> serial=<n> pdu=<Name>
#              class=<read|input|action>` lines).
#   ID         --keys-pane: the pane the exercise opened; --text-pane: the `text` fixture pane
#              (-iwez.exercisePanes text=ID, 80 columns, scripts/m2-fixtures.sh text).
#   --device   what the run was on: pad (a regular-width, multi-scene iPad: splits and the second
#              window must run, and tab-swipe must stay, §7.3 "iPad: no content swipes") or phone
#              (an iPhone: splits may skip with reason=compact, multi-window-lock with
#              reason=single-scene, and tab-swipe with its switch on must page, §7.3).
#   --window-mode  any (the default): multi-window-lock passes in either mode it logs; concurrent:
#              the leg ran where two windows of the app are in front at once (Stage Manager on an
#              iPad simulator, scripts/sim-session.sh M2_WINDOWING=stage-manager), so it must log
#              mode=concurrent, the per-pane lock contention between two foreground windows (§7.7).
# Checks (one `PASS|FAIL <name> <detail>` line each):
#   exercise/start (name=m2, the keys pane, text=<text pane>);
#   step/<step>, each of the 18 steps logged once with ok=yes and its details:
#     render-metal          renderer=MetalAtlasRenderer layer=CAMetalLayer redraws=2 frames=<n ≥ 2>
#                           drawn=yes restored=yes, cols and rows > 0
#     select-word           selected=yes copied=yes pasteboard=yes input_unchanged=yes (armed with the
#                           keyboard up before and after) disarmed=yes
#     select-visible        word=yes long_line=yes copied=yes pasteboard=yes
#     copy-sheet-from-menu  sheet=yes visible=<n ≥ 1> word=yes
#     reader-open           opened=yes long_line=1 wide_line=1 fragments=0
#     saved-command         rows=1 (the seeded command, alone in the sheet's list) prompted=name (its
#                           form asked for the {name} placeholder) sheet=yes rendered=yes sent=yes
#     accessory-swipe-up    customized=yes moved=controlC moved_shown=yes (the bar customized as
#                           Settings does, §7.5: ^C moved to the fixed keys and shown there)
#                           key=hyphen alternate=tilde docked=yes armed=yes
#     accessory-dpad        swipe=right swipe_arrows=1 drag=left drag_arrows=<n ≥ 2> tap_arrows=0
#                           docked=yes disarmed=yes
#     dictation-marked-text marked=yes caret_at_cursor=yes (the marked text's and the caret's rects
#                           are the terminal cursor's cell, §10.5) committed=yes disarmed=yes
#     pane-cycle            visited=<ids> back=<ids> wrap=no end_next=stay end_previous=stay
#                           split_tab=yes shortcut=cmd+opt+arrows
#     wheel                 grabbed=yes notches=<n ≥ 1> unarmed=yes unarmed_items=0
#                           unarmed_scrolled=<n ≥ 1> unarmed_events=0 armed=yes armed_items=<notches>
#                           fixture_events=<notches> plain_armed=yes plain_grabbed=no plain_items=0
#                           disarmed=yes
#     image-paste           image_only=yes upload=ok bytes=<n ≥ 1> sha256=<64 hex> in_directory=yes
#                           reached=yes, path=<directory>/iwez-paste-….png (macOS may prefix /private)
#     overview              opened=yes panes=<n ≥ 2> matched=<panes> thumbnails=<n ≥ panes> blocks=yes
#                           subscribed_all=yes thumbnail_rate=yes card_opened=yes
#     splits                splits=3 views=3 font_pt=<pt ≥ 7> (§7.7) sidebar=auto (the app hid the
#                           sidebar itself, §7.7, in either orientation; `forced` means the step had
#                           to) sidebar_ui_before=shown sidebar_ui=hidden (on screen, before and
#                           after) docked=yes focus=<4 ids, first = last> rearmed=yes splits_kept=yes
#                           disarmed=yes; on phone also skipped=yes reason=compact (on pad a skip
#                           fails)
#     multi-window-lock     windows=2, and second_shown first_armed first_reached second_armed
#                           last_holds last_reached other_refused returned disarmed =yes, plus
#                           by the logged mode (what the system did with two windows of the app):
#                           mode=concurrent (both windows in front: Stage Manager, windowed apps)
#                           both_active=yes revoked=yes chip=another-window closed=yes; mode=sequential
#                           (the second window replaced the first: iPadOS full-screen apps; a
#                           background window's destroyed session may stay connected, so closed is
#                           only logged) both_active=no
#                           second_active=yes first_left=yes first_released=yes; any other mode
#                           fails; with --window-mode concurrent only mode=concurrent passes; on
#                           phone also skipped=yes reason=single-scene (on pad a skip fails)
#     tab-swipe             off=stay switch=off back=yes (the swiped pane, the split fixture's
#                           first, on screen again); on pad device=pad on_expected=stay on=stay; on
#                           phone device=phone-portrait|phone-landscape on_expected=page on=page,
#                           landing on next_tab, which is not next_pane (a tab page, not a pane page)
#     pinch-overview        below_fit=yes off_zoomed=yes off_overview=no restored=yes on_overview=yes
#                           on_zoom_kept=yes closed=yes switch=off
#     focus-guards          composer_field=yes composer_kept=yes palette_field=yes palette_kept=yes
#                           closed=yes cover_unfocused=yes cover_refused=yes cover_copied=no lifted=yes
#                           disarmed=yes (it sends no input PDU: the run's expected PDU list has none
#                           for it, which pdu-trace-check.sh --expect enforces; a leaked key or paste
#                           also fails keys/bytes here, as the step runs on the keys pane)
#   exercise/order (the steps in that order, nothing else), exercise/pauses (render selection-menu
#   copy-sheet reader saved-commands accessory-docked split-tab overview, plus splits and
#   second-window unless their steps were skipped on phone, each logged with its ms= timeout and
#   acknowledged),
#   exercise/done (ok=yes steps=18 failed=0);
#   mux/text-pane (the text pane is 80 columns wide), mux/split-tab (the keys pane's workspace has a
#   tab of at least three panes), mux/pane-order (pane-cycle's visited= is the keys pane's
#   workspace in tab-major order, built here from the mux's last list: tabs in the mux's list order,
#   each tab's panes top to bottom, then left to right, §7.3; back= is that order reversed),
#   mux/clients (the final clients sample has an iWez client, no sample has more than one: the
#   windows share one connection per host, §7.7; and no iWez client ever has a focused pane:
#   paging, the overview and split focus are local, §7.7);
#   keys/bytes: the keys pane received exactly
#     ESC[200~ "m2-saved iwez end" ESC[201~ CR (the saved command), "~" (the customized swipe-up
#     alternate of "-"), Right, then as many Lefts as accessory-dpad's drag_arrows (the D-pad's swipe and held
#     drag; ESC [ or ESC O), ESC[200~ "m2 dictated phrase" ESC[201~ (the committed dictation),
#     ESC[200~ <image-paste's path> ESC[201~, then, unless multi-window-lock was skipped on phone,
#     ESC[200~ "m2-window-held" ESC[201~ (the first window's paste) and ESC[200~ "m2-window-last"
#     ESC[201~ (the second window's), and nothing else ("m2-window-first", the first window's send
#     once the second holds the pane, must be refused);
#   mouse/bytes: the mouse pane received exactly wheel's notches SGR wheel reports
#     (ESC [ < 64|65 ; column ; row M) and nothing else;
#   trace/mouse-events: the trace has exactly wheel's notches SendMouseEvent (class=input), so none
#     while input was not armed or on the pane that does not grab the mouse (§4.3, §7.3);
#   trace/no-actions: the trace has no action PDU at all, SetFocusedPane included (§7.7, §7.10).
# Exit 0 iff every check passed; 1 when one failed; 2 on usage or unreadable input.
set -uo pipefail
usage() { sed -n '2p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
LOG= MUX= KEYS_TEXT= MOUSE_TEXT= TRACE= KEYS_PANE= TEXT_PANE= DEVICE= WINDOW_MODE=any
while [ $# -gt 0 ]; do
  case $1 in
    --device) [ $# -ge 2 ] || usage; DEVICE=$2; shift 2 ;;
    --window-mode) [ $# -ge 2 ] || usage; WINDOW_MODE=$2; shift 2 ;;
    --log) [ $# -ge 2 ] || usage; LOG=$2; shift 2 ;;
    --mux) [ $# -ge 2 ] || usage; MUX=$2; shift 2 ;;
    --keys-text) [ $# -ge 2 ] || usage; KEYS_TEXT=$2; shift 2 ;;
    --mouse-text) [ $# -ge 2 ] || usage; MOUSE_TEXT=$2; shift 2 ;;
    --trace) [ $# -ge 2 ] || usage; TRACE=$2; shift 2 ;;
    --keys-pane) [ $# -ge 2 ] || usage; KEYS_PANE=$2; shift 2 ;;
    --text-pane) [ $# -ge 2 ] || usage; TEXT_PANE=$2; shift 2 ;;
    *) usage ;;
  esac
done
[ -n "$LOG" ] && [ -n "$MUX" ] && [ -n "$KEYS_TEXT" ] && [ -n "$MOUSE_TEXT" ] && [ -n "$TRACE" ] &&
  [[ $KEYS_PANE =~ ^[0-9]+$ ]] && [[ $TEXT_PANE =~ ^[0-9]+$ ]] && [[ $DEVICE =~ ^(pad|phone)$ ]] &&
  [[ $WINDOW_MODE =~ ^(any|concurrent)$ ]] || usage
for f in "$LOG" "$MUX" "$KEYS_TEXT" "$MOUSE_TEXT" "$TRACE"; do [ -r "$f" ] || { echo "m2-exercise-check: cannot read $f" >&2; exit 2; }; done

DEVICE=$DEVICE WINDOW_MODE=$WINDOW_MODE KEYS_PANE=$KEYS_PANE TEXT_PANE=$TEXT_PANE exec /usr/bin/perl -MJSON::PP -e '
use strict; use warnings;
my ($log, $mux, $keys_text, $mouse_text, $trace) = @ARGV;
my ($K, $T, $DEV, $WMODE) = ($ENV{KEYS_PANE}, $ENV{TEXT_PANE}, $ENV{DEVICE}, $ENV{WINDOW_MODE});
my $fails = 0;
# The ($$$) prototype evaluates each argument in scalar context, so a failed match in the condition
# is false, not an empty list that would shift the name into its place.
sub verdict($$$) { my ($ok, $name, $detail) = @_; print(($ok ? "PASS" : "FAIL"), " $name $detail\n"); $fails++ unless $ok; }
sub slurp { my ($f) = @_; open my $h, "<", $f or die "m2-exercise-check: $f: $!\n"; local $/; my $t = <$h>; $t }
sub fields { my ($s) = @_; my %f; for (split / /, $s) { $f{$1} = $2 if /^([A-Za-z_0-9]+)=(.*)$/ } %f }
# The bytes of a byte-echo pane'\''s text: one `k<hex> …` line per byte.
sub echoed { join "", map { /^k([0-9a-f]{2})\b/ ? chr(hex $1) : () } split /\n/, slurp($_[0]) }

# ---- the app log
my @STEPS = qw(render-metal select-word select-visible copy-sheet-from-menu reader-open saved-command
  accessory-swipe-up accessory-dpad dictation-marked-text pane-cycle wheel image-paste overview splits
  multi-window-lock tab-swipe pinch-overview focus-guards);
my @BASE_PAUSES = qw(render selection-menu copy-sheet reader saved-commands accessory-docked split-tab overview);
# Steps an iPhone may skip, with the only reason allowed, and the pause each logs when it runs. On
# a regular-width, multi-scene iPad (--device pad) they must run.
my %SKIP = ("splits" => ["compact", "splits"], "multi-window-lock" => ["single-scene", "second-window"]);
my (@start, %step_lines, @step_order, %pauses, %acks, @done, @refused);
open my $lh, "<", $log or die "m2-exercise-check: $log: $!\n";
while (my $line = <$lh>) {
  chomp $line;
  next unless $line =~ / IWEZ (exercise (\S+).*)$/;
  my ($event, $kind) = ($1, $2);
  if ($kind eq "start") { push @start, $event }
  elsif ($kind =~ /^step=(.+)$/) { push @{ $step_lines{$1} }, $event; push @step_order, $1 }
  elsif ($kind eq "pause") { my %f = fields($event); push @{ $pauses{$f{state} // "?"} }, $event }
  elsif ($kind eq "pause-ack") { my %f = fields($event); push @{ $acks{$f{state} // "?"} }, $event }
  elsif ($kind eq "done") { push @done, $event }
  elsif ($kind eq "refused" || $kind eq "failed" || $kind eq "reconnected") { push @refused, $event }
}
close $lh;
if (@start == 1) {
  my %f = fields($start[0]);
  verdict(($f{name} // "") eq "m2" && ($f{pane} // "") eq $K && ($f{text} // "") eq $T, "exercise/start",
    "$start[0] (want name=m2 pane=$K text=$T)");
} else {
  verdict(0, "exercise/start", scalar(@start) . " start lines" . (@refused ? "; $refused[0]" : ""));
}
# Detail fields a step line must carry, beyond ok=yes; ">0" wants a positive integer, ">1" one of
# at least 2, "hex64" a SHA-256 in hex.
my %STEP_DETAIL = (
  "render-metal" => { renderer => "MetalAtlasRenderer", layer => "CAMetalLayer", redraws => 2, frames => ">1",
    drawn => "yes", restored => "yes", cols => ">0", rows => ">0" },
  "select-word" => { selected => "yes", copied => "yes", pasteboard => "yes", input_unchanged => "yes",
    first_responder => "yes", soft_keyboard => "yes", disarmed => "yes" },
  "select-visible" => { word => "yes", long_line => "yes", copied => "yes", pasteboard => "yes" },
  "copy-sheet-from-menu" => { sheet => "yes", visible => ">0", word => "yes" },
  "reader-open" => { opened => "yes", long_line => 1, wide_line => 1, fragments => 0 },
  "saved-command" => { rows => 1, prompted => "name", sheet => "yes", rendered => "yes", sent => "yes" },
  "accessory-swipe-up" => { customized => "yes", moved => "controlC", moved_shown => "yes", key => "hyphen",
    alternate => "tilde", docked => "yes", armed => "yes" },
  "accessory-dpad" => { swipe => "right", swipe_arrows => 1, drag => "left", drag_arrows => ">1", tap_arrows => 0,
    docked => "yes", disarmed => "yes" },
  "dictation-marked-text" => { marked => "yes", caret_at_cursor => "yes", committed => "yes", disarmed => "yes" },
  "pane-cycle" => { wrap => "no", end_next => "stay", end_previous => "stay", split_tab => "yes",
    shortcut => "cmd+opt+arrows" },
  "wheel" => { grabbed => "yes", notches => ">0", unarmed => "yes", unarmed_items => 0, unarmed_scrolled => ">0",
    unarmed_events => 0, armed => "yes", plain_armed => "yes", plain_grabbed => "no", plain_items => 0,
    disarmed => "yes" },
  "image-paste" => { image_only => "yes", upload => "ok", bytes => ">0", sha256 => "hex64", in_directory => "yes",
    reached => "yes" },
  "overview" => { opened => "yes", panes => ">1", blocks => "yes", subscribed_all => "yes", thumbnail_rate => "yes",
    card_opened => "yes" },
  "splits" => { splits => 3, views => 3, sidebar => "auto", sidebar_ui_before => "shown", sidebar_ui => "hidden",
    docked => "yes", rearmed => "yes", splits_kept => "yes", disarmed => "yes" },
  "multi-window-lock" => { windows => 2, second_shown => "yes", first_armed => "yes", first_reached => "yes",
    second_armed => "yes", last_holds => "yes", last_reached => "yes", other_refused => "yes", returned => "yes",
    disarmed => "yes" },
  "tab-swipe" => { off => "stay", switch => "off", back => "yes" },
  "pinch-overview" => { below_fit => "yes", off_zoomed => "yes", off_overview => "no", restored => "yes",
    on_overview => "yes", on_zoom_kept => "yes", closed => "yes", switch => "off" },
  "focus-guards" => { composer_field => "yes", composer_kept => "yes", palette_field => "yes", palette_kept => "yes",
    closed => "yes", cover_unfocused => "yes", cover_refused => "yes", cover_copied => "no", lifted => "yes",
    disarmed => "yes" },
);
sub detail_off {
  my ($have, $want) = @_;
  return $have !~ /^[1-9][0-9]*$/ if $want eq ">0";
  return $have !~ /^[0-9]+$/ || $have < 2 if $want eq ">1";
  return $have !~ /^[0-9a-f]{64}$/ if $want eq "hex64";
  $have ne $want
}
# Checks across fields of one step line; each returns the problems found.
my %STEP_CROSS = (
  "wheel" => sub {
    my ($f) = @_;
    my $n = $f->{notches} // "";
    grep { defined } map { ($f->{$_} // "") eq $n ? undef : "$_=" . ($f->{$_} // "(none)") . " (want notches=$n)" }
      qw(armed_items fixture_events);
  },
  "image-paste" => sub {
    my ($f) = @_;
    my ($dir, $path) = ($f->{directory} // "", $f->{path} // "");
    (my $bare = $dir) =~ s{^/private(?=/tmp/)}{};
    $path =~ m{^(?:/private)?\Q$bare\E/iwez-paste-[A-Za-z0-9._-]+\.png$} ? ()
      : ("path=$path (want $dir/iwez-paste-….png)");
  },
  "overview" => sub {
    my ($f) = @_;
    my ($n, $m, $t) = ($f->{panes} // "", $f->{matched} // "", $f->{thumbnails} // "");
    ($m eq $n ? () : ("matched=$m (want panes=$n)")),
      ($t =~ /^[0-9]+$/ && $n =~ /^[0-9]+$/ && $t >= $n ? () : ("thumbnails=$t (want at least panes=$n)"));
  },
  "splits" => sub {
    my ($f) = @_;
    my @focus = split /,/, ($f->{focus} // "");
    my $font = $f->{font_pt} // "";
    (@focus == 4 && $focus[0] eq $focus[3] && keys(%{ { map { $_ => 1 } @focus } }) == 3 ? ()
      : ("focus=" . ($f->{focus} // "(none)") . " (want the three splits, back to the first)")),
      ($font =~ /^[0-9]+(?:\.[0-9]+)?$/ && $font >= 7 ? () : ("font_pt=" . ($font eq "" ? "(none)" : $font) . " (want at least 7, §7.7)"));
  },
  "multi-window-lock" => sub {
    my ($f) = @_;
    my $mode = $f->{mode} // "";
    my %want = $mode eq "concurrent" ? (both_active => "yes", revoked => "yes", chip => "another-window", closed => "yes")
      : $mode eq "sequential" ? (both_active => "no", second_active => "yes", first_left => "yes", first_released => "yes")
      : ();
    return ("mode=" . ($mode eq "" ? "(none)" : $mode) . " (want concurrent or sequential)") unless %want;
    return ("mode=$mode (want concurrent: --window-mode concurrent)") if $WMODE eq "concurrent" && $mode ne "concurrent";
    map { "$_=" . ($f->{$_} // "(none)") . " (want $want{$_} for mode=$mode)" } grep { ($f->{$_} // "") ne $want{$_} } sort keys %want;
  },
  "tab-swipe" => sub {
    my ($f) = @_;
    my ($on, $exp, $dev) = ($f->{on} // "", $f->{on_expected} // "", $f->{device} // "");
    # §7.3: the switch pages tabs on a phone; an iPad has no content swipes.
    my ($want_dev, $want) = $DEV eq "pad" ? ("pad", "stay") : ("phone-portrait|phone-landscape", "page");
    my @p;
    push @p, "device=$dev (want $want_dev on --device $DEV)" unless $dev =~ /^(?:$want_dev)$/;
    push @p, "on_expected=$exp (want $want on --device $DEV)" unless $exp eq $want;
    push @p, "on=$on (want $want on --device $DEV)" unless $on eq $want;
    push @p, "landed=" . ($f->{landed} // "(none)") . " (want next_tab=" . ($f->{next_tab} // "") . ")"
      if $on eq "page" && ($f->{landed} // "") ne ($f->{next_tab} // "-");
    # A pane page would land on the same tab'\''s next pane: the swipe must start where that differs.
    push @p, "next_pane=" . ($f->{next_pane} // "(none)") . " (want a pane other than next_tab=" . ($f->{next_tab} // "") . ")"
      if $on eq "page" && (($f->{next_pane} // "-") eq "-" || ($f->{next_pane} // "") eq ($f->{next_tab} // ""));
    @p;
  },
);
my %sf;
my %skipped;
for my $s (@STEPS) {
  my $lines = $step_lines{$s} // [];
  if (@$lines != 1) { verdict(0, "step/$s", scalar(@$lines) . " lines for this step"); next }
  my %f = fields($lines->[0]);
  $sf{$s} = \%f;
  my @off;
  if (($f{skipped} // "") eq "yes" && $SKIP{$s}) {
    if ($DEV eq "pad") {
      push @off, "skipped=yes reason=" . ($f{reason} // "(none)") . " on --device pad (want the step to run)";
    } else {
      $skipped{$s} = 1;
      push @off, "reason=" . ($f{reason} // "(none)") . " (want $SKIP{$s}[0])" unless ($f{reason} // "") eq $SKIP{$s}[0];
    }
  } else {
    my $want = $STEP_DETAIL{$s};
    @off = map { "$_=" . ($f{$_} // "(none)") . " (want $want->{$_})" } grep { detail_off($f{$_} // "", $want->{$_}) } sort keys %$want;
    push @off, $STEP_CROSS{$s}->(\%f) if $STEP_CROSS{$s};
  }
  verdict(($f{ok} // "") eq "yes" && !@off, "step/$s", $lines->[0] . (@off ? "; @off" : ""));
}
my %known = map { $_ => 1 } @STEPS;
my @seen = grep { $known{$_} } @step_order;
my @unknown = grep { !$known{$_} } @step_order;
verdict("@seen" eq "@STEPS" && !@unknown, "exercise/order",
  "logged: @step_order" . ("@seen" eq "@STEPS" && !@unknown ? "" : " (want: @STEPS)"));
my @PAUSES = (@BASE_PAUSES, map { $SKIP{$_}[1] } grep { $sf{$_} && !$skipped{$_} } sort keys %SKIP);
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

# ---- the mux
my ($list, @clients);
open my $mh, "<", $mux or die "m2-exercise-check: $mux: $!\n";
while (my $line = <$mh>) {
  chomp $line;
  next unless $line =~ /^(sample|final) (\d+) (list|clients) (.*)$/;
  my ($what, $json) = ($3, $4);
  next if $json eq "null";
  my $v = eval { decode_json($json) };
  next unless ref $v eq "ARRAY";
  if ($what eq "list") { $list = $v } else { push @clients, $v }
}
close $mh;
if (!$list) {
  verdict(0, "mux/$_", "no list line in the mux samples") for qw(text-pane split-tab pane-order);
} else {
  my ($text) = grep { $_->{pane_id} == $T } @$list;
  my $cols = $text ? $text->{size}{cols} : undef;
  verdict($text && $cols == 80, "mux/text-pane", $text ? "pane $T is $cols columns (want 80)" : "pane $T is not in the list");
  my ($keys) = grep { $_->{pane_id} == $K } @$list;
  if (!$keys) {
    verdict(0, "mux/$_", "the keys pane $K is not in the list") for qw(split-tab pane-order);
  } else {
    my $ws = $keys->{workspace};
    # Tabs in the order the mux lists them (the core builds its tab-major sequence from the same
    # ListPanes order), each tab'\''s panes top to bottom, then left to right.
    my (@tabs, %panes);
    my $i = 0;
    for my $p (@$list) {
      $i++;
      next unless $p->{workspace} eq $ws;
      push @tabs, $p->{tab_id} unless $panes{$p->{tab_id}};
      push @{ $panes{$p->{tab_id}} }, [$p->{top_row}, $p->{left_col}, $i, $p->{pane_id}];
    }
    my @order = map { map { $_->[3] } sort { $a->[0] <=> $b->[0] || $a->[1] <=> $b->[1] || $a->[2] <=> $b->[2] } @{ $panes{$_} } } @tabs;
    my @big = grep { @{ $panes{$_} } >= 3 } @tabs;
    verdict(scalar(@big) >= 1, "mux/split-tab", "workspace $ws: tabs with at least three panes: " . (@big ? "@big" : "none"));
    my $f = $sf{"pane-cycle"} // {};
    my ($visited, $back) = ($f->{visited} // "", $f->{back} // "");
    my $want = join ",", @order;
    my $want_back = join ",", reverse @order;
    verdict($visited eq $want && $back eq $want_back && @order >= 2, "mux/pane-order",
      "pane-cycle visited=" . ($visited eq "" ? "(none)" : $visited) . " back=" . ($back eq "" ? "(none)" : $back)
      . "; mux tab-major order of workspace $ws: $want");
  }
}
my @focused = grep { defined $_->{focused_pane_id} } grep { ($_->{hostname} // "") =~ /^iWez/ } map { @$_ } @clients;
my @iwez_end = @clients ? grep { ($_->{hostname} // "") =~ /^iWez/ } @{ $clients[-1] } : ();
# §7.7: every window shares the host'\''s one connection, so no sample shows two iWez clients.
my $most = 0;
for my $sample (@clients) { my $n = grep { ($_->{hostname} // "") =~ /^iWez/ } @$sample; $most = $n if $n > $most }
verdict(@iwez_end >= 1 && $most <= 1 && !@focused, "mux/clients",
  scalar(@iwez_end) . " iWez client(s) in the last clients sample ("
  . join(", ", map { ($_->{hostname} // "?") . " pid " . ($_->{pid} // "?") } @iwez_end) . "); "
  . scalar(@clients) . " clients samples, at most $most iWez client(s) in one (want 1); iWez clients with a focused pane: "
  . scalar(@focused) . (@focused ? " (focused_pane_id $focused[0]{focused_pane_id})" : ""));

# ---- the keys pane
my $bytes = echoed($keys_text);
my ($bo, $bc) = ("\e\\[200~", "\e\\[201~");
my $drag = ($sf{"accessory-dpad"} // {})->{drag_arrows} // "";
$drag = 0 unless $drag =~ /^[0-9]+$/;
my $path = ($sf{"image-paste"} // {})->{path} // "";
$path = "(no image-paste path logged)" if $path eq "" || $path eq "-";
my $window = $skipped{"multi-window-lock"} ? "" : "${bo}m2-window-held${bc}${bo}m2-window-last${bc}";
my $want = qr/^${bo}m2-saved iwez end${bc}\r~\e[\[O]C(?:\e[\[O]D){$drag}${bo}m2 dictated phrase${bc}${bo}\Q$path\E${bc}$window\z/;
my $hex = unpack "H*", $bytes;
if ($bytes =~ $want) {
  verdict(1, "keys/bytes", length($bytes) . " bytes as expected: $hex");
} else {
  verdict(0, "keys/bytes", length($bytes) . " bytes, not the expected sequence: $hex");
}

# ---- the mouse pane
my $notches = ($sf{"wheel"} // {})->{notches} // "";
my $mouse = echoed($mouse_text);
my $reports = () = $mouse =~ /\e\[<6[45];[0-9]+;[0-9]+M/g;
verdict($notches =~ /^[1-9][0-9]*\z/ && $mouse =~ /^(?:\e\[<6[45];[0-9]+;[0-9]+M){$notches}\z/, "mouse/bytes",
  length($mouse) . " bytes, $reports SGR wheel report(s) (want exactly wheel notches=" . ($notches eq "" ? "(none)" : $notches)
  . " and nothing else): " . unpack("H*", $mouse));

# ---- the trace
my (%count, @actions);
open my $th, "<", $trace or die "m2-exercise-check: $trace: $!\n";
while (my $line = <$th>) {
  next if $line =~ /^#/;
  next unless $line =~ /\bpdu=(\S+) class=(\S+)/;
  $count{$1}++;
  push @actions, $1 if $2 eq "action";
}
close $th;
my $events = $count{SendMouseEvent} // 0;
verdict($notches =~ /^[1-9][0-9]*$/ && $events == $notches, "trace/mouse-events",
  "$events SendMouseEvent in the trace (want exactly wheel notches=" . ($notches eq "" ? "(none)" : $notches) . ")");
my %kinds;
$kinds{$_}++ for @actions;
verdict(!@actions, "trace/no-actions", scalar(@actions) . " action PDU(s) in the trace, SetFocusedPane "
  . ($count{SetFocusedPane} // 0) . (@actions ? ": " . join(", ", map { "$_ x$kinds{$_}" } sort keys %kinds) : ""));
exit($fails ? 1 : 0);
' "$LOG" "$MUX" "$KEYS_TEXT" "$MOUSE_TEXT" "$TRACE"
