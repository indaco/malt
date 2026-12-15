#!/usr/bin/perl
# scripts/lib/tui_pty_drive.pl
#
# PTY driver for the `mt tui` end-to-end tests. BSD script(1) cannot set or
# resize a pseudo-terminal's window size, so it cannot exercise the dashboard's
# resize path; this driver uses the base-system `IO::Pty` (ships with macOS
# system Perl under /System/Library/Perl/Extras — no Xcode CLT needed) to run
# `mt tui` under a real pty whose winsize we control via TIOCSWINSZ.
#
# Usage:
#   perl tui_pty_drive.pl <capfile> <cols> <rows> -- <cmd> [args...]  < actions
#
# The action program is read from stdin, one action per line:
#   mark LABEL        write "\n@@LABEL@@\n" into the capture (phase separator)
#   send BYTES        write BYTES to the pty (\t \n \r \e \xHH escapes honoured)
#   put BYTES         like send, but returns at once (no trailing settle)
#   trickle SECS DELAY BYTES  send BYTES every DELAY seconds for SECS;
#                     prints "TRICKLE_MAX_GAP=<secs>", the longest gap between sends
#   paste SECS A B    put A, pause SECS, put B; prints "PASTE_MAX_GAP=<secs>",
#                     the longest gap between writes
#   pause SECS        keep capturing for exactly SECS
#   settle [secs]     read+capture until output goes idle (default 0.6s window)
#   resize COLS ROWS  TIOCSWINSZ the pty; the kernel delivers SIGWINCH
#   quitwait [secs]   wait for the child to exit, capturing its final bytes
#
# Captured bytes (raw, control sequences intact) go to <capfile>. The line
# "EXIT_STATUS=<n>" is printed to stdout: the child's exit code, or -999 if it
# had to be killed (never exited on its own).

use strict;
use warnings;
use IO::Pty;
use IO::Select;
use Time::HiRes qw(time sleep);

my ($capfile, $cols, $rows, @cmd) = @ARGV;
die "usage: tui_pty_drive.pl <capfile> <cols> <rows> <cmd...>\n" unless @cmd;

open(my $cap, '>:raw', $capfile) or die "open $capfile: $!";

my $pty = IO::Pty->new;
$pty->set_winsize($rows, $cols);    # initial geometry the child's first TIOCGWINSZ sees

my $pid = fork // die "fork: $!";
if (!$pid) {
  # Child: adopt the slave as the controlling terminal so `mt tui` sees a tty.
  $pty->make_slave_controlling_terminal;
  my $slave = $pty->slave;
  open(STDIN,  '<&', $slave) or die "child stdin: $!";
  open(STDOUT, '>&', $slave) or die "child stdout: $!";
  open(STDERR, '>&', $slave) or die "child stderr: $!";
  close($slave);
  close($pty);
  exec(@cmd) or die "exec @cmd: $!";
}

$pty->close_slave;
my $sel = IO::Select->new($pty);

# Read whatever the child has emitted into the capture until it falls idle for
# `idle` seconds or the `total` window elapses. Tolerant timing (poll/settle,
# not a fixed sleep) keeps the e2e from being flaky under load.
sub drain {
  my ($total, $idle) = @_;
  $total //= 0.6;
  $idle  //= 0.2;
  my $end  = time + $total;
  my $last = time;
  while (time < $end) {
    if ($sel->can_read(0.04)) {
      my $buf;
      my $n = sysread($pty, $buf, 65536);
      last if !defined $n || $n == 0;
      print $cap $buf;
      $last = time;
    } elsif (time - $last > $idle) {
      last;
    }
  }
}

sub unescape {
  my $s = shift // '';
  $s =~ s/\\x([0-9A-Fa-f]{2})/chr(hex($1))/ge;    # \xHH — arbitrary control bytes (e.g. \x03 = Ctrl-C)
  $s =~ s/\\t/\t/g;
  $s =~ s/\\n/\n/g;
  $s =~ s/\\r/\r/g;
  $s =~ s/\\e/\e/g;
  return $s;
}

# Write `data` while still reading the child's output: a large paste would
# otherwise deadlock once the child blocks writing a frame nobody reads.
# Each gap runs from before one write to after the next, so a stall on either
# side of a write counts.
my ($last_write, $max_gap) = (undef, 0);
sub send_bytes {
  my ($data) = @_;
  $pty->blocking(0);
  while (length $data) {
    my $before = time;
    my $n = syswrite($pty, $data, 512);
    if ($n) {
      my $gap = time - ($last_write // $before);
      $max_gap = $gap if $gap > $max_gap;
      $last_write = $before;
    }
    last if !defined $n && !$!{EAGAIN};    # the child is gone (EIO)
    substr($data, 0, $n) = '' if $n;
    if ($sel->can_read(0)) {
      my $buf;
      my $r = sysread($pty, $buf, 65536);
      last if defined $r && $r == 0;    # EOF
      print $cap $buf if $r;
    } elsif (length $data) {
      sleep 0.01;
    }
  }
  $pty->blocking(1);
}

sub child_alive { return waitpid($pid, 1) == 0 }

drain();    # the first paint, before any action

my $status = -1;
while (my $line = <STDIN>) {
  chomp $line;
  next if $line eq '';
  my ($op, $rest) = split /\s+/, $line, 2;
  if ($op eq 'mark') {
    print $cap "\n\@\@$rest\@\@\n";
  } elsif ($op eq 'send') {
    send_bytes(unescape($rest));
    drain();
  } elsif ($op eq 'put') {
    send_bytes(unescape($rest));
  } elsif ($op eq 'trickle') {
    my ($secs, $delay, $bytes) = split /\s+/, $rest, 3;
    my $end = time + $secs;
    my ($prev, $gap) = (undef, 0);
    while (time < $end) {
      my $now = time;
      $gap = $now - $prev if defined $prev && $now - $prev > $gap;
      $prev = $now;
      send_bytes(unescape($bytes));
      drain($delay, 99);
    }
    # A stalled runner can open a quiet window the app reads as "input stopped".
    print "TRICKLE_MAX_GAP=$gap\n";
  } elsif ($op eq 'paste') {
    my ($secs, $first, $second) = split /\s+/, $rest, 3;
    ($last_write, $max_gap) = (undef, 0);
    send_bytes(unescape($first));
    drain($secs, 99);
    send_bytes(unescape($second));
    print "PASTE_MAX_GAP=$max_gap\n";
  } elsif ($op eq 'pause') {
    drain($rest, 99);
  } elsif ($op eq 'settle') {
    drain($rest // 0.6);
  } elsif ($op eq 'resize') {
    my ($c, $r) = split /\s+/, $rest;
    $pty->set_winsize($r, $c);
    drain();
  } elsif ($op eq 'quitwait') {
    my $timeout = $rest // 1.5;
    my $end = time + $timeout;
    while (time < $end) {
      my $w = waitpid($pid, 1);
      if ($w != 0) {
        # Report the child's own exit code (or -signal if it was signalled),
        # not the raw wait status, so callers can assert e.g. the exit-2 refusal.
        $status = ($? & 127) ? -($? & 127) : ($? >> 8);
        last;
      }
      drain(0.1, 0.05);
    }
    if (child_alive()) {
      kill 'KILL', $pid;
      waitpid($pid, 0);
      $status = -999;
    }
    drain(0.3, 0.1);    # capture the terminal-restore bytes emitted on exit
  } else {
    die "unknown action: $line\n";
  }
}

close($cap);
print "EXIT_STATUS=$status\n";
