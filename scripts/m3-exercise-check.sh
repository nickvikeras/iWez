#!/bin/bash
# usage: scripts/m3-exercise-check.sh --log APP_LOG --mux SAMPLES --trace TRACE --expect FILE --pane P --other Q [--device pad|phone]
# Checks one run of the app's scripted M3 exercise (`-iwez.exercise m3`: resize to phone, DESIGN
# §7.10, §10.6) against a throwaway mux, from files only (it runs nothing but
# scripts/pdu-trace-check.sh):
#   APP_LOG    the launch's log: its `IWEZ exercise …` lines (start, step, pause, pause-ack, expected,
#              done).
#   SAMPLES    the mux: `sample|final <unix_ms> list <json>` (and `… clients <json>`) lines
#              (`query sample` / `query final` of scripts/throwaway.sh or scripts/remote-throwaway.sh),
#              the first sample taken before the launch; lines whose json is null are skipped.
#   TRACE      the launch's PDU trace (the app's pdu_trace_path).
#   FILE       the exercise's own expected PDU list (Documents/traces/exercise-expected-*.txt); a
#              missing FILE fails exercise/expected and trace/expect.
#   P, Q       P: the pane the exercise opened, the active pane of a two-pane tab (Q split right, so
#              the new pane P is active); Q: that tab's other pane (-iwez.exercisePanes other=Q).
#   --device   what the run was on (pad or phone); it is reported in exercise/start, and the checks
#              are the same on both.
# The log contract (the builder's m3 contract, shared with the app's M3 exercise runner): every
# step line is `exercise step=<step> ok=yes|no <details>`, the five steps in this order, with
# these detail fields (<size> is <C>x<R> with C, R > 0; <token> is [a-z][a-z-]*):
#   offer           active=enabled other=disabled other_reason=<token>
#   resize-cancel   asked=yes cancelled=yes sent=0 (cancelled=yes: the question asked was still up
#                   after the resize-ask pause, and its Cancel closed it)
#   resize-confirm  tab=<id> before=<size> phone=<size> result=ok zoomed=yes size=<size> chip=yes
#   restore-leave   left=board|page restore=ok exact=yes size=<size> zoomed=no record=no
#   restore-chip    resized=yes phone=<size> restore=ok exact=yes size=<size> zoomed=no record=no
# where each phone= (the size a resize sent) fits P's tab in the first mux sample (C at most the
# tab's columns, R at most its rows: the size a zoomed pane gets, §10.6); and the pauses
# resize-ask, phone-sized and restored, each `exercise pause state=<s> ms=<n>` and acknowledged
# with `exercise pause-ack state=<s> … acked=yes`.
# Checks (one `PASS|FAIL <name> <detail>` line each):
#   exercise/start (name=m3 pane=P other=Q); step/<step> for each step above (logged once, ok=yes,
#   its details); exercise/order (the five steps in that order, nothing else); exercise/pauses;
#   exercise/expected (`exercise expected path=traces/exercise-expected-….txt pdus=7`, and FILE
#   lists exactly: pdu=SetClientId class=input, then twice pdu=SetPaneZoomed class=action
#   zoomed=true, pdu=Resize class=action, pdu=SetPaneZoomed class=action zoomed=false);
#   exercise/done (ok=yes steps=5 failed=0);
#   mux/layout-restored: P's tab (from the first list sample) in the first and the last list sample
#     has the same panes, each with equal cols, rows, left_col, top_row and is_active, and none is
#     zoomed in the last (at least two list samples);
#   mux/phone-size-seen: both resizes show in the list samples (the app holds each phone size for
#     1.5 s, M3ExercisePlan.phoneSizeHold): a run of consecutive samples with P zoomed at
#     resize-confirm's phone=, then a later run at restore-chip's phone=, the two apart by at least
#     one sample in which P is not zoomed at the first size (the restore between them);
#   mux/active-kept: P is in every list sample and is its tab's active pane in each (zooming
#     focuses the pane it zooms, so only the active pane is offered: the desktop's focus stays);
#   trace/expect: `scripts/pdu-trace-check.sh --expect FILE TRACE`, its summary and verdict.
# Then `RESULT: PASS|FAIL`. Exit 0 iff every check passed; 1 when one failed; 2 on usage or
# unreadable input.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
usage() { sed -n '2p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
LOG= MUX= TRACE= EXPECT= PANE= OTHER= DEVICE=
while [ $# -gt 0 ]; do
  case $1 in
    --log) [ $# -ge 2 ] || usage; LOG=$2; shift 2 ;;
    --mux) [ $# -ge 2 ] || usage; MUX=$2; shift 2 ;;
    --trace) [ $# -ge 2 ] || usage; TRACE=$2; shift 2 ;;
    --expect) [ $# -ge 2 ] || usage; EXPECT=$2; shift 2 ;;
    --pane) [ $# -ge 2 ] || usage; PANE=$2; shift 2 ;;
    --other) [ $# -ge 2 ] || usage; OTHER=$2; shift 2 ;;
    --device) [ $# -ge 2 ] || usage; DEVICE=$2; shift 2 ;;
    *) usage ;;
  esac
done
[ -n "$LOG" ] && [ -n "$MUX" ] && [ -n "$TRACE" ] && [ -n "$EXPECT" ] && [[ $PANE =~ ^[0-9]+$ ]] &&
  [[ $OTHER =~ ^[0-9]+$ ]] && [ "$PANE" != "$OTHER" ] && { [ -z "$DEVICE" ] || [[ $DEVICE =~ ^(pad|phone)$ ]]; } || usage
for f in "$LOG" "$MUX" "$TRACE"; do [ -r "$f" ] || { echo "m3-exercise-check: cannot read $f" >&2; exit 2; }; done

# trace/expect: pdu-trace-check.sh's own verdict, run here so the perl below only reads files.
TRACE_CHECK_OUT=""
TRACE_CHECK_STATUS=missing
if [ -r "$EXPECT" ]; then
  TRACE_CHECK_OUT=$("$ROOT/scripts/pdu-trace-check.sh" --expect "$EXPECT" "$TRACE" 2>&1)
  TRACE_CHECK_STATUS=$?
fi

PANE=$PANE OTHER=$OTHER DEVICE=${DEVICE:-unspecified} TRACE_CHECK_OUT=$TRACE_CHECK_OUT \
  TRACE_CHECK_STATUS=$TRACE_CHECK_STATUS exec /usr/bin/perl -MJSON::PP -e '
use strict; use warnings;
my ($log, $mux, $trace, $expect) = @ARGV;
my ($P, $Q, $DEV) = ($ENV{PANE}, $ENV{OTHER}, $ENV{DEVICE});
my $fails = 0;
# The ($$$) prototype evaluates each argument in scalar context, so a failed match in the condition
# is false, not an empty list that would shift the name into its place.
sub verdict($$$) { my ($ok, $name, $detail) = @_; print(($ok ? "PASS" : "FAIL"), " $name $detail\n"); $fails++ unless $ok; }
sub fields { my ($s) = @_; my %f; for (split / /, $s) { $f{$1} = $2 if /^([A-Za-z_0-9]+)=(.*)$/ } %f }
sub size_of { my ($s) = @_; defined $s && $s =~ /^([1-9][0-9]*)x([1-9][0-9]*)$/ ? ($1, $2) : () }

# ---- the log contract (see the header)
my @STEPS = qw(offer resize-cancel resize-confirm restore-leave restore-chip);
my %STEP_DETAIL = (
  "offer" => { active => "enabled", other => "disabled", other_reason => "token" },
  "resize-cancel" => { asked => "yes", cancelled => "yes", sent => "0" },
  "resize-confirm" => { tab => "id", before => "size", phone => "size", result => "ok", zoomed => "yes", size => "size",
    chip => "yes" },
  "restore-leave" => { left => "board|page", restore => "ok", exact => "yes", size => "size", zoomed => "no", record => "no" },
  "restore-chip" => { resized => "yes", phone => "size", restore => "ok", exact => "yes", size => "size", zoomed => "no",
    record => "no" },
);
my @PAUSES = qw(resize-ask phone-sized restored);
my @EXPECTED_PDUS = ("pdu=SetClientId class=input",
  ("pdu=SetPaneZoomed class=action zoomed=true", "pdu=Resize class=action", "pdu=SetPaneZoomed class=action zoomed=false") x 2);
sub detail_off {
  my ($have, $want) = @_;
  return !size_of($have) if $want eq "size";
  return $have !~ /^[0-9]+$/ if $want eq "id";
  return $have !~ /^[a-z][a-z-]*$/ if $want eq "token";
  return $have !~ /^(?:$want)$/ if $want =~ /\|/;
  $have ne $want
}

# ---- the app log
my (@start, %step_lines, @step_order, %pauses, %acks, @expected_lines, @done, @refused);
open my $lh, "<", $log or die "m3-exercise-check: $log: $!\n";
while (my $line = <$lh>) {
  chomp $line;
  next unless $line =~ / IWEZ (exercise (\S+).*)$/;
  my ($event, $kind) = ($1, $2);
  if ($kind eq "start") { push @start, $event }
  elsif ($kind =~ /^step=(.+)$/) { push @{ $step_lines{$1} }, $event; push @step_order, $1 }
  elsif ($kind eq "pause") { my %f = fields($event); push @{ $pauses{$f{state} // "?"} }, $event }
  elsif ($kind eq "pause-ack") { my %f = fields($event); push @{ $acks{$f{state} // "?"} }, $event }
  elsif ($kind eq "expected") { push @expected_lines, $event }
  elsif ($kind eq "done") { push @done, $event }
  elsif ($kind eq "refused" || $kind eq "failed" || $kind eq "reconnected") { push @refused, $event }
}
close $lh;

# ---- the mux: every non-null list sample, in order
my @lists;
open my $mh, "<", $mux or die "m3-exercise-check: $mux: $!\n";
while (my $line = <$mh>) {
  chomp $line;
  next unless $line =~ /^(sample|final) (\d+) list (.*)$/;
  next if $3 eq "null";
  my $v = eval { decode_json($3) };
  push @lists, [$1, $2, $v] if ref $v eq "ARRAY";
}
close $mh;
sub pane_in { my ($list, $id) = @_; my ($p) = grep { $_->{pane_id} == $id } @$list; $p }
my $first = @lists ? $lists[0][2] : undef;
my $first_p = $first ? pane_in($first, $P) : undef;
my $tab = $first_p ? $first_p->{tab_id} : undef;
sub tab_panes { my ($list) = @_; sort { $a->{pane_id} <=> $b->{pane_id} } grep { $_->{tab_id} == $tab } @$list }
# The tab'\''s size: the extent of its panes (a zoomed pane gets exactly this size).
my ($tab_cols, $tab_rows);
if (defined $tab) {
  for (tab_panes($first)) {
    my ($c, $r) = ($_->{left_col} + $_->{size}{cols}, $_->{top_row} + $_->{size}{rows});
    $tab_cols = $c if !defined $tab_cols || $c > $tab_cols;
    $tab_rows = $r if !defined $tab_rows || $r > $tab_rows;
  }
}

# ---- log verdicts
if (@start == 1) {
  my %f = fields($start[0]);
  verdict(($f{name} // "") eq "m3" && ($f{pane} // "") eq $P && ($f{other} // "") eq $Q, "exercise/start",
    "$start[0] (want name=m3 pane=$P other=$Q; device=$DEV)");
} else {
  verdict(0, "exercise/start", scalar(@start) . " start lines" . (@refused ? "; $refused[0]" : ""));
}
my %sf;
for my $s (@STEPS) {
  my $lines = $step_lines{$s} // [];
  if (@$lines != 1) { verdict(0, "step/$s", scalar(@$lines) . " lines for this step"); next }
  my %f = fields($lines->[0]);
  $sf{$s} = \%f;
  my $want = $STEP_DETAIL{$s};
  my @off = map { "$_=" . ($f{$_} // "(none)") . " (want $want->{$_})" } grep { detail_off($f{$_} // "", $want->{$_}) } sort keys %$want;
  if (($s eq "resize-confirm" || $s eq "restore-chip") && (my ($c, $r) = size_of($f{phone}))) {
    if (!defined $tab_cols) {
      push @off, "phone=$f{phone} (no first mux sample with pane $P: the tab'\''s size is unknown)";
    } elsif ($c > $tab_cols || $r > $tab_rows) {
      push @off, "phone=$f{phone} (want at most the tab'\''s size ${tab_cols}x$tab_rows)";
    }
  }
  verdict(($f{ok} // "") eq "yes" && !@off, "step/$s", $lines->[0] . (@off ? "; @off" : ""));
}
my %known = map { $_ => 1 } @STEPS;
my @seen = grep { $known{$_} } @step_order;
my @unknown = grep { !$known{$_} } @step_order;
verdict("@seen" eq "@STEPS" && !@unknown, "exercise/order",
  "logged: @step_order" . ("@seen" eq "@STEPS" && !@unknown ? "" : " (want: @STEPS)"));
my @missing = grep { !$pauses{$_} || !grep { / ms=[1-9][0-9]*(?: |$)/ } @{ $pauses{$_} } } @PAUSES;
my @unacked = grep { $pauses{$_} && !grep { my %f = fields($_); ($f{acked} // "") eq "yes" } @{ $acks{$_} // [] } } @PAUSES;
my @extra = grep { my $p = $_; !grep { $_ eq $p } @PAUSES } sort keys %pauses;
verdict(!@missing && !@unacked, "exercise/pauses", "want @PAUSES, each acknowledged"
  . (@missing ? "; missing: @missing" : "; all logged") . (@unacked ? "; not acknowledged: @unacked" : "")
  . (@extra ? "; also: @extra" : ""));
{
  my @off;
  if (@expected_lines == 1) {
    my %f = fields($expected_lines[0]);
    push @off, "path=" . ($f{path} // "(none)") . " (want traces/exercise-expected-….txt)"
      unless ($f{path} // "") =~ m{^(?:Documents/)?traces/exercise-expected-[A-Za-z0-9._-]+\.txt$};
    push @off, "pdus=" . ($f{pdus} // "(none)") . " (want " . scalar(@EXPECTED_PDUS) . ")" unless ($f{pdus} // "") eq scalar(@EXPECTED_PDUS);
  } else {
    push @off, scalar(@expected_lines) . " expected lines (want 1)";
  }
  if (open my $eh, "<", $expect) {
    my @have;
    while (my $e = <$eh>) {
      $e =~ s/^\s+|\s+$//g;
      next if $e eq "" || $e =~ /^#/;
      push @have, join " ", split /\s+/, $e;
    }
    close $eh;
    push @off, "the list is: " . join("; ", @have) . " (want: " . join("; ", @EXPECTED_PDUS) . ")"
      unless join("\n", @have) eq join("\n", @EXPECTED_PDUS);
  } else {
    push @off, "cannot read the expected list $expect";
  }
  verdict(!@off, "exercise/expected", ($expected_lines[0] // "no expected line") . (@off ? "; @off" : "; the list is the contract'\''s " . scalar(@EXPECTED_PDUS) . " PDUs"));
}
if (@done == 1) {
  my %f = fields($done[0]);
  verdict(($f{ok} // "") eq "yes" && ($f{steps} // "") eq scalar(@STEPS) && ($f{failed} // "") eq "0", "exercise/done", $done[0]);
} else {
  verdict(0, "exercise/done", scalar(@done) . " done lines" . (@refused ? "; $refused[0]" : ""));
}

# ---- mux verdicts
sub layout { my ($p) = @_; sprintf "%d:%dx%d@%d,%d%s", $p->{pane_id}, $p->{size}{cols}, $p->{size}{rows}, $p->{left_col}, $p->{top_row}, ($p->{is_active} ? "*" : "") }
if (!defined $tab) {
  verdict(0, "mux/$_", @lists ? "pane $P is not in the first list sample" : "no list line in the mux samples")
    for qw(layout-restored phone-size-seen active-kept);
} else {
  my @before = tab_panes($first);
  my @after = tab_panes($lists[-1][2]);
  my $layout_first = join " ", map { layout($_) } @before;
  my $layout_last = join " ", map { layout($_) } @after;
  my @zoomed = map { $_->{pane_id} } grep { $_->{is_zoomed} } @after;
  my $has_q = grep { $_->{pane_id} == $Q } @before;
  verdict(@lists >= 2 && $layout_last eq $layout_first && !@zoomed && $has_q, "mux/layout-restored",
    "tab $tab (pane:colsxrows\@left,top, * active) first [$layout_first] last [$layout_last]; " . scalar(@lists) . " list samples"
    . (@lists >= 2 ? "" : " (want at least 2)") . (@zoomed ? "; zoomed at the end: @zoomed" : "")
    . ($has_q ? "" : "; pane $Q is not in the tab"));
  # One run of samples per resize, in order: the first resize'\''s run at its phone size, then,
  # after the sample that ends it, the second'\''s. Samples without P count for neither (active-kept
  # reports them).
  my @cycles = map { [$_, size_of(($sf{$_} // {})->{phone})] } ("resize-confirm", "restore-chip");
  my ($cycle, $in_run, @hits, @zoomed_sizes) = (0, 0, 0, 0);
  for my $l (@lists) {
    my $p = pane_in($l->[2], $P) or next;
    push @zoomed_sizes, "$p->{size}{cols}x$p->{size}{rows}" if $p->{is_zoomed};
    next if $cycle > $#cycles;
    my (undef, $c, $r) = @{ $cycles[$cycle] };
    if (defined $c && $p->{is_zoomed} && $p->{size}{cols} == $c && $p->{size}{rows} == $r) {
      ($hits[$cycle], $in_run) = ($hits[$cycle] + 1, 1);
    } elsif ($in_run) {
      ($cycle, $in_run) = ($cycle + 1, 0);
    }
  }
  my %uniq;
  my @per_cycle = map {
    my ($step, $c, $r) = @{ $cycles[$_] };
    "$step: $hits[$_] sample(s) at " . (defined $c ? "${c}x$r" : "(no phone= logged)")
  } 0 .. $#cycles;
  verdict(!grep({ !defined $cycles[$_][1] || !$hits[$_] } 0 .. $#cycles), "mux/phone-size-seen",
    "pane $P zoomed at the logged phone size, per resize: " . join("; ", @per_cycle)
    . "; pane $P zoomed sizes seen: " . (@zoomed_sizes ? join(",", grep { !$uniq{$_}++ } @zoomed_sizes) : "none"));
  my ($absent, @inactive) = (0);
  for my $l (@lists) {
    my $p = pane_in($l->[2], $P);
    if (!$p) { $absent++; next }
    push @inactive, "$l->[0] $l->[1]" unless $p->{is_active};
  }
  verdict(!$absent && !@inactive, "mux/active-kept",
    "pane $P active in " . (scalar(@lists) - $absent - scalar(@inactive)) . " of " . scalar(@lists) . " list samples"
    . ($absent ? "; absent from $absent" : "") . (@inactive ? "; not active at: " . join(", ", @inactive[0 .. ($#inactive < 2 ? $#inactive : 2)]) : ""));
}

# ---- the trace
my $status = $ENV{TRACE_CHECK_STATUS};
my @out = split /\n/, $ENV{TRACE_CHECK_OUT};
my ($summary) = grep { /^summary / } @out;
my @why = grep { /^(?:violation|FAIL|pdu-trace-check:)/ } @out;
if ($status eq "missing") {
  verdict(0, "trace/expect", "the expected list $expect cannot be read");
} else {
  verdict($status eq "0", "trace/expect", "pdu-trace-check.sh --expect exit $status: " . ($summary // "no summary")
    . (@why ? "; " . join("; ", @why[0 .. ($#why < 3 ? $#why : 3)]) : ""));
}
print "RESULT: ", ($fails ? "FAIL ($fails failed)" : "PASS"), "\n";
exit($fails ? 1 : 0);
' "$LOG" "$MUX" "$TRACE" "$EXPECT"
