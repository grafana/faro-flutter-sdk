#!/usr/bin/env perl
# Convert release-note markdown (stdin) to Slack mrkdwn (stdout).
# Usage: perl release-notes-to-slack.pl <release-url> [max-chars]
#
# Slack rejects section text over 3000 characters. The caller adds a title and
# this script adds a footer, so the default budget for the notes is 2500.
# Code (inline and fenced) is copied as is: only &, < and > are escaped.
use strict;
use warnings;
use utf8;

binmode(STDIN, ':encoding(UTF-8)');
binmode(STDOUT, ':encoding(UTF-8)');

my $release_url = shift // die "release url required\n";
my $max_chars = shift // 2500;

sub escape_slack {
  my ($s) = @_;
  $s =~ s/&/&amp;/g;
  $s =~ s/</&lt;/g;
  $s =~ s/>/&gt;/g;
  return $s;
}

my @lines;
my $in_fence = 0;
my $seen_text = 0;
while (my $line = <STDIN>) {
  $line =~ s/\r?\n\z//;

  if ($line =~ /^\s*```/) {
    $in_fence = !$in_fence;
    push @lines, '```';
    next;
  }
  if ($in_fence) {
    push @lines, escape_slack($line);
    next;
  }
  # The first line may be the release title; the caller prints its own.
  my $first = !$seen_text && $line =~ /\S/;
  $seen_text = 1 if $first;
  next if $first && $line =~ /^#{1,2} /;

  # Park inline code behind placeholders so later rules cannot touch it.
  my @code;
  $line =~ s/`([^`]+)`/push @code, '`' . escape_slack($1) . '`'; "\x00$#code\x00"/ge;

  $line = escape_slack($line);
  $line =~ s/\*\*(.+?)\*\*/\x01$1\x02/g;
  $line =~ s/^#{1,6} (.*)$/*$1*/;
  $line =~ s/^(\s*)[*-] /$1• /;
  $line =~ s/[\x01\x02]/*/g;
  $line =~ s/\*\*/*/g;    # bold that spans lines leaves a lone pair behind

  # Absolute links become Slack links. Slack drops relative ones, so keep the label.
  $line =~ s{\[([^\]]+)\]\((https?://(?:[^()\s]|\([^()]*\))+)\)}{<$2|$1>}g;
  $line =~ s{\[([^\]]+)\]\([^)]*\)}{$1}g;

  $line =~ s/\x00(\d+)\x00/$code[$1]/g;
  push @lines, $line;
}

my $text = join("\n", @lines);
$text =~ s/\n{3,}/\n\n/g;
$text =~ s/\A\s+//;
$text =~ s/\s+\z//;

if (length($text) > $max_chars) {
  $text = substr($text, 0, $max_chars);
  # Cut at a line boundary. One oversized line has none: drop it, keep the link.
  $text =~ s/\n[^\n]*\z// or $text = '';
  my $fences = () = $text =~ /^```$/mg;
  $text .= "\n```" if $fences % 2;    # close a code block the cut left open
  my $footer = "_…truncated. See <$release_url|the full release>._";
  $text = $text eq '' ? $footer : "$text\n\n$footer";
}

print "$text\n";
