#!/usr/bin/perl
# Mouse-grabbing byte echo, the keys.pl of mouse input (DESIGN §7.3, §12.1): puts its terminal in
# raw mode like keys.pl, turns on mouse reporting (DECSET 1000, press/release tracking) with SGR
# encoding (DECSET 1006), so the pane reports MOUSE_GRABBED, and prints every byte it reads on its
# own line as "k<two hex digits> <cat -v form>", in the order the bytes arrived. A wheel notch
# then shows up as the bytes of ESC [ < 64|65 ; COL+1 ; ROW+1 M.
# Prints "mouse ready" once both modes are on. Turns both modes off and restores the terminal on
# EOF, SIGTERM and SIGHUP.
# usage: perl mouse.pl
use strict;
use warnings;
use POSIX qw(:termios_h);
$| = 1;

my $saved = POSIX::Termios->new;
$saved->getattr(0) or die "mouse.pl: tcgetattr: $!\n";
my $t = POSIX::Termios->new;
$t->getattr(0) or die "mouse.pl: tcgetattr: $!\n";
$t->setlflag($t->getlflag & ~(ECHO | ECHONL | ICANON | ISIG | IEXTEN));
$t->setiflag($t->getiflag & ~(BRKINT | ICRNL | INLCR | IGNCR | ISTRIP | IXON));
$t->setcc(VMIN, 1);
$t->setcc(VTIME, 0);
$t->setattr(0, TCSANOW) or die "mouse.pl: tcsetattr: $!\n";

my $restored = 0;
sub restore {
    return if $restored++;
    print "\e[?1006l\e[?1000l";
    $saved->setattr(0, TCSANOW);
}
$SIG{TERM} = $SIG{HUP} = sub { restore(); exit 0 };
END { restore() }

print "\e[?1000h\e[?1006h";
print "mouse ready\n";

sub cat_v {
    my ($b) = @_;
    my $meta = $b >= 0x80 ? 'M-' : '';
    $b &= 0x7f;
    return $meta . ($b == 0x7f ? '^?' : $b < 0x20 ? '^' . chr($b + 0x40) : chr($b));
}

while (1) {
    my $n = sysread(STDIN, my $buf, 4096);
    die "mouse.pl: read: $!\n" unless defined $n;
    last if $n == 0;
    printf "k%02x %s\n", $_, cat_v($_) for unpack 'C*', $buf;
}
