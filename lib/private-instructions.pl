#!/usr/bin/env perl
# Literal, case-insensitive private-instruction markers. Only locations and numeric marker ids
# are printed, never marker text or matched content.
#   git ls-files -z | perl private-instructions.pl worktree <markers>
#   perl private-instructions.pl history <markers> <repo> <revision arguments...>
use strict;
use warnings;

my ($mode, $marker_file, $repo, @revisions) = @ARGV;
open(my $mf, '<', $marker_file) or die "cannot read private-instruction markers\n";
my @markers;
while (my $raw = <$mf>) {
  chomp $raw;
  $raw =~ s/\r\z//;
  $raw =~ s/^[ \t]+//;
  $raw =~ s/[ \t]+\z//;
  next if $raw eq '' || $raw =~ /^#/;
  push @markers, { id => scalar(@markers) + 1, folded => lc($raw) };
}
exit 0 unless @markers;

if ($mode eq 'worktree') {
  local $/ = "\0";
  while (my $path = <STDIN>) {
    chomp $path;
    next if -l $path || -d $path;
    open(my $fh, '<', $path) or die "cannot read a tracked file\n";
    {
      local $/ = "\n";
      my $line_number = 0;
      while (my $line = <$fh>) {
        $line_number++;
        my $folded = lc($line);
        for my $marker (@markers) {
          print "$path\t$line_number\t$marker->{id}\n" if index($folded, $marker->{folded}) >= 0;
        }
      }
    }
    close($fh) or die "cannot finish reading a tracked file\n";
  }
} elsif ($mode eq 'history') {
  defined $repo && @revisions or die "history mode needs a repository and revision range\n";
  open(my $log, '-|', 'git', '-C', $repo, 'log', @revisions, '--format=%H') or die "cannot list unpublished commits\n";
  while (my $commit = <$log>) {
    chomp $commit;
    next unless $commit =~ /^[0-9a-f]+$/;
    open(my $diff, '-|', 'git', '-C', $repo, 'diff-tree', '--root', '-m', '--no-commit-id', '--no-renames',
      '--diff-filter=AM', '--name-only', '-r', '-z', $commit, '--') or die "cannot list changed files\n";
    local $/ = "\0";
    while (my $path = <$diff>) {
      chomp $path;
      open(my $blob, '-|', 'git', '-C', $repo, 'show', "$commit:$path") or die "cannot read a changed file\n";
      my $hits = '';
      {
        local $/ = "\n";
        my $line_number = 0;
        while (my $line = <$blob>) {
          $line_number++;
          my $folded = lc($line);
          for my $marker (@markers) {
            $hits .= "$path\t$line_number\t$commit\t$marker->{id}\n" if index($folded, $marker->{folded}) >= 0;
          }
        }
      }
      close($blob) or die "cannot finish reading a changed file\n";
      print $hits;
    }
    close($diff) or die "cannot finish listing changed files\n";
  }
  close($log) or die "cannot finish listing unpublished commits\n";
} else {
  die "unknown private-instruction scan mode\n";
}
