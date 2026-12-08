#!/usr/bin/perl
# Key echo, like `cat -v` for single bytes: puts its terminal in raw mode (no echo, no signals, no
# input translation, so Ctrl-C arrives as the byte 0x03 and Enter as 0x0d) and prints every byte
# it reads on its own line as "k<two hex digits> <cat -v form>", in the order the bytes arrived.
# `wezterm cli get-text` then shows exactly what reached the pane (DESIGN §6.6, §12.1).
# Prints "keys ready" once raw mode is set; input written before that line may be translated.
# usage: perl keys.pl
use strict;
use warnings;
use POSIX qw(:termios_h);
$| = 1;

my $t = POSIX::Termios->new;
$t->getattr(0) or die "keys.pl: tcgetattr: $!\n";
$t->setlflag($t->getlflag & ~(ECHO | ECHONL | ICANON | ISIG | IEXTEN));
$t->setiflag($t->getiflag & ~(BRKINT | ICRNL | INLCR | IGNCR | ISTRIP | IXON));
$t->setcc(VMIN, 1);
$t->setcc(VTIME, 0);
$t->setattr(0, TCSANOW) or die "keys.pl: tcsetattr: $!\n";
print "keys ready\n";

sub cat_v {
    my ($b) = @_;
    my $meta = $b >= 0x80 ? 'M-' : '';
    $b &= 0x7f;
    return $meta . ($b == 0x7f ? '^?' : $b < 0x20 ? '^' . chr($b + 0x40) : chr($b));
}

while (1) {
    my $n = sysread(STDIN, my $buf, 4096);
    die "keys.pl: read: $!\n" unless defined $n;
    last if $n == 0;
    printf "k%02x %s\n", $_, cat_v($_) for unpack 'C*', $buf;
}
