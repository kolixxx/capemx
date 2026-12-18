#!/usr/bin/perl
# test_cape_api.pl
# Connectivity / authentication check for the CAPE (or legacy Cuckoo 2.x) REST API
# used by CapeMX. It only reads data; it never submits anything.
#
# Usage: perl test_cape_api.pl [api_url] [api_token] [cape|cuckoo]
#   CAPE   example: perl test_cape_api.pl http://10.0.0.5:8000/apiv2 MYTOKEN
#   Cuckoo example: perl test_cape_api.pl http://10.0.0.5:8090 MYTOKEN cuckoo
#
# Based on test_cuckoo_api.pl, copyright (C) 2012 Xavier Mertens <xavier(at)rootshell(dot)be>

use LWP::UserAgent;
use HTTP::Request::Common qw(GET);
use JSON::PP ();
use strict;
use warnings;

my $api_url   = shift || "http://127.0.0.1:8000/apiv2";
my $api_token = shift || "";
my $flavor    = lc(shift || "cape");
die "flavor must be cape or cuckoo\n" unless $flavor eq "cape" || $flavor eq "cuckoo";

$api_url =~ s/\/+$//;
my $scheme = ($flavor eq "cuckoo") ? "Bearer" : "Token";
my $slash  = ($flavor eq "cuckoo") ? "" : "/";

print "Sandbox type : $flavor\n";
print "API URL      : $api_url\n";
print "API token    : " . ($api_token ne "" ? "configured (sent as '$scheme ...')" : "not set") . "\n\n";

my $ua = LWP::UserAgent->new(timeout => 15);

sub check {
    my ($title, $path) = @_;
    print "$title  [GET $api_url/$path$slash]\n";
    my $req = GET "$api_url/$path$slash";
    $req->header('Authorization' => "$scheme $api_token") if $api_token ne "";
    my $res = $ua->request($req);
    my $body = $res->decoded_content // "";

    if (!$res->is_success) {
        if ($res->code == 401 || $res->code == 403) {
            print "  x HTTP " . $res->code . ": authentication/permission problem.\n";
            print "    -> CAPE: set token_auth_enabled = yes in conf/api.conf, create a token for a user in the\n";
            print "       Django admin, and pass it here. Cuckoo 2.x: use the api_token from conf/cuckoo.conf.\n\n";
        } elsif ($res->code == 404) {
            print "  x HTTP 404: wrong URL. CAPE expects http://HOST:8000/apiv2 (web interface port + /apiv2).\n\n";
        } else {
            print "  x " . $res->status_line . "\n";
            print "    $body\n\n" if $body ne "";
        }
        return 0;
    }

    my $data = eval { JSON::PP->new->decode($body) };
    if (ref($data) eq 'HASH' && $data->{error} && !(ref($data->{error}) eq 'ARRAY' && !@{$data->{error}})) {
        my $why = $data->{error_value} // $body;
        $why = JSON::PP->new->canonical->encode($why) if ref($why);
        print "  ! The API answered, but reported: $why\n";
        print "    (CAPE disables some read-only endpoints by default in conf/api.conf; that is fine for CapeMX.)\n\n";
        return 1;
    }
    print "  ok  " . (length($body) > 160 ? substr($body, 0, 160) . "..." : $body) . "\n\n";
    return 1;
}

my @results;
if ($flavor eq "cape") {
    push @results, check("Test 1: tasks list", "tasks/list");
    push @results, check("Test 2: machines (labels to use in <guest>)", "machines/list");
    push @results, check("Test 3: routes available for <route>", "exitnodes");
} else {
    push @results, check("Test 1: status", "cuckoo/status");
    push @results, check("Test 2: tasks list", "tasks/list");
}

print "=" x 60 . "\n";
if (grep { !$_ } @results) {
    print "At least one request failed at HTTP level; read the hints above before enabling CapeMX.\n";
} else {
    print "The API is reachable and the credentials were accepted.\n";
}
print "Submitting files needs [filecreate] (and [urlcreate] for URLs) enabled in conf/api.conf (CAPE: yes by default).\n";
print "=" x 60 . "\n";
