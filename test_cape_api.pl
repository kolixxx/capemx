#!/usr/bin/perl
# test_cape_api.pl
# Connectivity and token check for the CAPE REST API used by CapeMX.
# It creates no task: it calls the file submission endpoint without a file.
#
# Usage: perl test_cape_api.pl API_URL API_TOKEN
#   Example: perl test_cape_api.pl http://192.168.31.27:8000/apiv2 0123456789abcdef...
#
# Based on test_cuckoo_api.pl, copyright (C) 2012 Xavier Mertens <xavier(at)rootshell(dot)be>

use LWP::UserAgent;
use HTTP::Request::Common qw(POST);
use JSON::PP ();
use strict;
use warnings;

my $api_url   = shift or die "Usage: perl $0 API_URL API_TOKEN\n";
my $api_token = shift // "";
$api_url =~ s/\/+$//;

my $url = "$api_url/tasks/create/file/";
print "POST $url (no file attached, nothing is submitted)\n";
print "Token: " . ($api_token ne "" ? "set" : "NOT SET") . "\n\n";

my $ua  = LWP::UserAgent->new(timeout => 15);
my $req = POST $url, Content_Type => 'form-data', Content => [];
$req->header('Authorization' => "Token $api_token") if $api_token ne "";
my $res  = $ua->request($req);
my $body = $res->decoded_content // "";
my $data = eval { JSON::PP->new->decode($body) };
my $why  = (ref($data) eq 'HASH') ? ($data->{error_value} // "") : "";
$why = JSON::PP->new->canonical->encode($why) if ref($why);

print "HTTP " . $res->code . "\n";
print "$body\n\n" if $body ne "" && length($body) < 400;

if ($res->code == 200 && $why =~ /No file was submitted/i) {
    print "OK: CAPE is reachable, the token is accepted and file submission is enabled.\n";
    exit 0;
}
if ($res->code == 500 && $res->header('Client-Warning')) {
    print "FAIL: no connection to CAPE (" . $res->message . "). Check the address, port 8000 and firewalls.\n";
} elsif ($res->code == 401 || $res->code == 403) {
    print "FAIL: the token was not accepted. Use the token of the CAPE API user (README, step 1).\n";
} elsif ($res->code == 404) {
    print "FAIL: wrong URL. It must look like http://CAPE_HOST:8000/apiv2\n";
} elsif ($res->code =~ /^30\d$/) {
    print "FAIL: redirected to " . ($res->header('Location') // "?") . ". Check http/https and the host name.\n";
} elsif ($why ne "") {
    print "FAIL: CAPE answered: $why\n";
} else {
    print "FAIL: unexpected answer, see above.\n";
}
exit 1;
