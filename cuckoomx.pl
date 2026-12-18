#!/usr/bin/perl
# CuckooMX.pl
# Content-filter for the Postfix MTA which submit attached documents to a
# CAPE Sandbox (CAPEv2) instance for automatic analysis through its REST API.
#
# Copyright (C) 2012 Xavier Mertens <xavier(at)rootshell(dot)be>
#
# Redistribution and use in source and binary forms, with or without
# modification, are permitted provided that the following conditions
# are met:
# 1. Redistributions of source code must retain the above copyright
# notice, this list of conditions and the following disclaimer.
# 2. Redistributions in binary form must reproduce the above copyright
# notice, this list of conditions and the following disclaimer in the
# documentation and/or other materials provided with the distribution.
# 3. Neither the name of copyright holders nor the names of its
# contributors may be used to endorse or promote products derived
# from this software without specific prior written permission.
#
# THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
# ``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED
# TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
# PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL COPYRIGHT HOLDERS OR CONTRIBUTORS
# BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
# CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
# SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
# INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
# CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
# ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
# POSSIBILITY OF SUCH DAMAGE.
#
# History
# -------
# 2012/06/20	First release
# 2012/07/03	Added processing of URLs inside the body
# 2012/07/04	Added libmagic support for better detection of files
#

use Archive::Extract;
# use Archive::Rar;
use Digest::MD5;
use File::LibMagic;
use File::Path qw(make_path remove_tree);
use File::Temp;
use MIME::Parser;
use Sys::Syslog;
use URI::Find;
use XML::XPath;
use XML::XPath::XMLParser;
use LWP::UserAgent;
use HTTP::Request::Common qw(POST);
use JSON::PP ();
use strict;
use warnings;

# Postfix must receive one of the following code in case
# of problems. We do NOT use die() here!
use constant EX_TEMPFAIL	=> 75;  # Mail sent to the deferred queue (retry)
# EX_UNAVAILABLE (69) would bounce the mail to its sender: this filter never uses it.

# Any die() outside an eval (a broken config, a library error) must defer the
# mail, never bounce it: Postfix treats exit status 255 as a permanent failure
# and returns the mail to the sender.
my $workDirReady = 0;
$SIG{__DIE__} = sub {
	return if $^S;			# inside an eval: the caller handles it
	my $msg = shift;
	$msg =~ s/\s+/ /g;
	syslogOutput("Fatal error, mail deferred: $msg");
	cleanup() if $workDirReady;
	exit EX_TEMPFAIL;
};

# ----------------------------------------------------------
# Default Configuration (to be configured via cuckoomx.conf)
# ----------------------------------------------------------
my $syslogProgram	= "cuckoomx";
my $configFile		= "/data/cuckoo/conf/cuckoomx.conf";
my $sendmailPath	= "/usr/sbin/sendmail";
my $syslogFacility	= "mail";
my $cuckooApiUrl	= "http://127.0.0.1:8000/apiv2";
my $cuckooApiToken	= "";
my $cuckooVM		= "";		# empty = the sandbox picks any machine
my $taskRoute		= "inetsim";	# empty = sandbox default route (routing.conf)
my $taskOptions		= "";
my $outputDir		= "/data/cuckoo/quarantine"; # Work directory, a subdirectory per mail (PID)
my $notifyEmail		= "xavier\@example.com";
my $processZip		= 1;
my $processRar		= 1;
my $processUrl		= 0;

# Define the file types to ignore
# By default, we don't care about plain text, HTML files and images.
my @suspiciousFiles;
my @suspiciousURLs;
my @ignoreMimes;
my @ignoreURLs;

# Read running parameters
if (!eval { readConfigFile($configFile) }) {
	my $err = $@ || "";
	$err =~ s/\s+/ /g;
	syslogOutput("Cannot load configuration from $configFile, mail deferred: $err");
	exit EX_TEMPFAIL;
}

# Create our working directory
$outputDir = $outputDir . '/' . $$;
if (! -d $outputDir && !make_path("$outputDir", { mode => 0700 })) {
	syslogOutput("mkdir($outputDir) failed: $!");
	exit EX_TEMPFAIL;
}
$workDirReady = 1;

# Save the mail from STDIN
if (!open(OUT, ">$outputDir/content.tmp")) {
	syslogOutput("Write to \"$outputDir/content.tmp\" failed: $!");
	exit EX_TEMPFAIL;
}
while(<STDIN>) {
	print OUT $_;
}
close(OUT);

# Save the sender & recipients passed by Postfix
if (!open(OUT, ">$outputDir/args.tmp")) {
	syslogOutput("Write to \"$outputDir/args.tmp\" failed: $!");
	exit EX_TEMPFAIL;
}
foreach my $arg (@ARGV) {
	print OUT $arg . " ";
}
close(OUT);

# Extract MIME types from the message. Parts go to their own subdirectory so that
# attachment or archive member names can never overwrite content.tmp / args.tmp.
my $partsDir = "$outputDir/parts";
if (! -d $partsDir && !make_path($partsDir, { mode => 0700 })) {
	syslogOutput("mkdir($partsDir) failed: $!");
	exit EX_TEMPFAIL;
}
my $parser = new MIME::Parser;
$parser->output_dir($partsDir);
my $entity = eval { $parser->parse_open("$outputDir/content.tmp") };
if (!$entity) {
	# Unparsable message: deliver it untouched rather than bounce or defer it.
	syslogOutput("Cannot parse the message, delivering it without analysis: " . ($@ || "unknown error"));
	deliverMail();
	cleanup();
	exit 0;
}

# Extract sender and recipient(s)
my $headers = $entity->head;
my $from = $headers->get('From') // "";
my $subject = $headers->get('Subject') // "";
chomp($from);
chomp($subject);

syslogOutput("Processing mail from: $from ($subject)");

# Step 1 : Extract URLs from content (optional)
($processUrl) && processURLs("$outputDir/content.tmp");

# Step 2 : Recursively process the MIME entities
processMIMEParts($entity);

if (! @suspiciousFiles && ! @suspiciousURLs) {
	# No MIME data extracted, send the (safe) mail immediately
	deliverMail();
	cleanup();
	exit 0;
} 
else {
	# Submit suspicious files to CAPE
	syslogOutput("Files to process: " . @suspiciousFiles);
	for my $f (@suspiciousFiles) {
		submitFile($f);
	}

	# Submit suspicious URLs to CAPE (optional)
	if ($processUrl) {
		syslogOutput("URLs to process: " . @suspiciousURLs);	
		foreach my $u (@suspiciousURLs) {
			submitURL($u);
		}
	}

	# Now, mail is always delivered; the files are already uploaded to CAPE.
	deliverMail();
	cleanup();
}
exit 0;

#
# cleanup - remove this mail's work directory
#
sub cleanup {
	remove_tree($outputDir, { error => \my $err });
	syslogOutput("Cannot delete \"$outputDir\"") if $err && @$err;
}

#
# getPackage	Use File::LibMagic to guess the file type
#		and return the right analysis package
#
# Input:	$f - Path of file to analyze
# Output:	undef  - do not analyze (e.g. a diff/patch attachment)
#		""     - let CAPE choose the package itself
#		"name" - analysis package name
#
# An empty package is the safest answer for unknown types: CAPE inspects the
# file itself.
#
sub getPackage {
	my $f = shift || return undef;
	my $flm = File::LibMagic->new();
	my $b = $flm->describe_filename("$f");
	if ( $b =~ /Microsoft [Office ]*PowerPoint/i ) {
		return("ppt");
	}
	elsif ( $b =~ /Microsoft [Office ]*Excel/i ) {
		return("xls");
	}
	elsif ($b =~ /Microsoft [Office ]*Word/i ||
	    $b =~ /Composite Document File V\d Document/i	 ||
	    $b =~ /Rich Text Format/i) {
		return("doc");
	}
	elsif ( $b =~ /PDF Document/i) {
		return("pdf");
	}
	elsif ( $b =~ /HTML document/i) {
		# No forced browser package (the guest may have no Firefox).
		return("");
	}
	elsif ( $b =~ /PHP script/i) {
		# CAPE has no "php" package.
		return("");
	}
	elsif ( $b =~ /diff output/i) {
		return(undef);
	}
	elsif ( $b =~ /PE32.*\(DLL\)/i) {
		return("dll");
	}
	elsif ( $b =~ /PE32|MS-DOS executable/i) {
		return("exe");
	}
	else {
		return("");
	}
}

#
# processMIMEParts
# 

sub processMIMEParts
{
	my $entity = shift || return;
	for my $part ($entity->parts) {
		if($part->mime_type eq 'multipart/alternative' ||
		   $part->mime_type eq 'multipart/related' ||
		   $part->mime_type eq 'multipart/mixed' ||
		   $part->mime_type eq 'multipart/signed' ||
		   $part->mime_type eq 'multipart/report' ||
		   $part->mime_type eq 'message/rfc822' ) {
			# Recursively process the message
			processMIMEParts($part);
		}
		else {
			my $type = lc  $part->mime_type;
			my $bh = $part->bodyhandle;
			syslogOutput("Dumped: \"" . $bh->{MB_Path} . "\" (" . $type . ")");
			# Ignore our trusted MIME-types
			if (!grep {$_ eq $type} @ignoreMimes) {
				# Uncompress ZIP archives
				if ($type =~ m{^application/(zip|x-zip|x-zip-compressed)$}i && $processZip) { 
					my $ae = Archive::Extract->new( archive => $bh->{MB_Path});
					# Each archive gets its own directory (see $partsDir above).
					my $zipDir = File::Temp::tempdir("zip-XXXXXX", DIR => $outputDir);
					my $zip = $ae->extract(to => $zipDir);
					if (!$zip) {
						# Encrypted or broken archive: send it as is (CAPE unpacks archives
						# itself) instead of deferring the mail over and over.
						syslogOutput("Cannot extract files from \"" . $bh->{MB_Path} . "\", submitting the archive itself: " . $ae->error);
						push(@suspiciousFiles, $bh->{MB_Path});
					}
					else {
						# files() is an array ref; skip directory entries.
						foreach my $f (@{$ae->files}) {
							push(@suspiciousFiles, $zipDir . "/" . $f) if -f $zipDir . "/" . $f && ! -l $zipDir . "/" . $f;
						}
					}
				}
				# *** TODO ***
				# elsif ($type eq "application/x-rar" && $processRar)) {
				# 	my $rar = new Archive::Rar();
				# 	$rar->Extract(-archive => $bh->{MB_Path}
				# }
				# else {
				else {
					push(@suspiciousFiles, $bh->{MB_Path});
				}
			}
		}
	}
	return;
}

#
# processURLs
#
sub processURLs {
	my $content = shift || return;
	syslogOutput("DEBUG: processURLs($content)");
	my $buffer = "";
	if (! open(IN, "<$content")) {
		syslogOutput("processURLs: Cannot read $content: $!, URLs skipped");
		return;
	}
	while(<IN>) { $buffer = $buffer . $_; }
	close(IN);

	# Reformat text 
	$buffer =~ s/=\n//g;    # Remove trailing "="

	my $finder = URI::Find->new(
			sub {
				my $u = shift;
				my $matchExclude = 0;
				if ($u =~ /^http[s]*:\/\//) { # Process only HTTP(S) URI
					if (!($u =~ /\.(jpg|jpeg|png|gif)$/i)) { # Ignore common pictures & files
						foreach my $iu (@ignoreURLs) {
							($u =~ /$iu/i) && $matchExclude++;
						}
						if (!$matchExclude && 
						    !(grep { $_ eq $u } @suspiciousURLs)) {
							# URLs not excluded and not already found -> save it
							push(@suspiciousURLs, $u);
						}
						#else {
						#	syslogOutput("DEBUG: Exclude: $u");
						#}
					}
				}
				#else {
				#	syslogOutput("DEBUG: Ignoring URI: $u");
				#}
			}
		     );
	$finder->find(\$buffer);
	return; 
}

#
# apiEndpoint - Build the full URL of a sandbox API endpoint
#
sub apiEndpoint {
	my $endpoint = shift;
	my $base = $cuckooApiUrl;
	$base =~ s/\/+$//;
	# CAPE (Django) wants a trailing slash; a redirect would drop the POST body.
	return $base . "/" . $endpoint . "/";
}

#
# postTask - POST a task to the sandbox API and log the outcome.
# Returns 1 on success, 0 on failure. Never defers/bounces the mail.
#
sub postTask {
	my ($what, $api, $form) = @_;

	# Parameters shared by file and URL submissions (empty values are not sent).
	# CAPE takes timeout, enforce_timeout and priority as task fields, not inside "options".
	my (@opts, @taskFields);
	foreach my $kv (split /\s*,\s*/, $taskOptions) {
		next if $kv eq "";
		if ($kv =~ /^(timeout|enforce_timeout|priority)\s*=\s*(\S+)$/i) {
			push @taskFields, (lc($1) => $2);
		} else {
			push @opts, $kv;
		}
	}
	push @$form, (machine => $cuckooVM)   if $cuckooVM ne "";
	push @$form, (route   => $taskRoute)  if $taskRoute ne "";
	push @$form, (options => join(",", @opts)) if @opts;
	push @$form, @taskFields;

	my $ua = LWP::UserAgent->new(timeout => 120);
	my $request = POST $api, Content_Type => 'form-data', Content => $form;

	# CAPE token authentication: "Authorization: Token <key>".
	$request->header('Authorization' => "Token $cuckooApiToken") if $cuckooApiToken ne "";

	my $response = $ua->request($request);

	if (!$response->is_success) {
		my $error_detail = $response->status_line;
		if ($response->code == 401 || $response->code == 403) {
			$error_detail .= " (Authentication failed - check api-token: it must be the token of the CAPE API user, see README)";
		} elsif ($response->code == 404) {
			$error_detail .= " (API endpoint not found - check api-url; CAPE expects http://HOST:8000/apiv2)";
		} elsif ($response->code =~ /^30\d$/) {
			$error_detail .= " (redirected - check api-url scheme/host; a POST must not be redirected)";
		}
		syslogOutput("Sandbox API $what submission failed: $error_detail");
		if ($response->content) {
			syslogOutput("API error details: " . $response->decoded_content);
		}
		return 0;
	}

	# CAPE can answer HTTP 200 with {"error": true, "error_value": "..."}.
	my $body = $response->decoded_content;
	my $data = eval { JSON::PP->new->decode($body) };
	if (ref($data) eq 'HASH' && $data->{error} && !(ref($data->{error}) eq 'ARRAY' && !@{$data->{error}})) {
		my $why = $data->{error_value} || $body;
		$why = JSON::PP->new->canonical->encode($why) if ref($why);
		syslogOutput("Sandbox API rejected $what: $why");
		return 0;
	}
	syslogOutput("Sandbox API $what submission succeeded: $body");
	return 1;
}

#
# submitFile
#
sub submitFile {
	my $file = shift || return;

	# Compute MD5 hash (for logging and potential future dedup via API)
	if (!open(FILE, "$file")) {
		syslogOutput("Open \"$file\" failed: $!");
		exit EX_TEMPFAIL;
	}
	binmode(FILE);
	my $md5Digest = Digest::MD5->new->addfile(*FILE)->hexdigest;
	close(FILE);

	my $package = getPackage($file);
	if (!defined($package)) {
		syslogOutput("File \"$file\" (MD5: $md5Digest) is not analyzable (diff/patch), skipping submission");
		return;
	}

	my $api = apiEndpoint("tasks/create/file");
	syslogOutput("Submitting file \"$file\" (MD5: $md5Digest, package: " . ($package ne "" ? $package : "auto") .
		", route: " . ($taskRoute ne "" ? $taskRoute : "sandbox-default") . ") to $api");

	my @form = ( file => [ $file ] );
	push @form, (package => $package) if $package ne "";
	postTask("file \"$file\"", $api, \@form);
}

#
# submitURL
#
sub submitURL {
	my $url = shift || return;

	my $api = apiEndpoint("tasks/create/url");
	syslogOutput("Submitting URL \"$url\" (route: " . ($taskRoute ne "" ? $taskRoute : "sandbox-default") .
		") to $api");

	my @form = ( url => "$url" );
	postTask("URL \"$url\"", $api, \@form);
}

#
# deliverMail - Send the mail back
#
sub deliverMail {
	# Read saved arguments
	if (! open(IN, "<$outputDir/args.tmp")) {
		syslogOutput("deliverMail: Cannot read $outputDir/args.tmp: $!, mail deferred");
		cleanup();
		exit EX_TEMPFAIL;
	}
	my $sendmailArgs = <IN>;
	close(IN);
	
	# Read mail content
	if (! open(IN, "<$outputDir/content.tmp")) {
		syslogOutput("deliverMail: Cannot read $outputDir/content.tmp: $!, mail deferred");
		cleanup();
		exit EX_TEMPFAIL;
	}
	
	# Spawn a sendmail process. List form, no shell: addresses come from remote
	# senders and may contain ; $ ` and the like, which must never be interpreted.
	syslogOutput("Spawn=$sendmailPath -G -i $sendmailArgs");
	if (! open(SENDMAIL, "|-", $sendmailPath, "-G", "-i", @ARGV)) {
		syslogOutput("deliverMail: Cannot spawn: $sendmailPath $sendmailArgs: $!");
		exit EX_TEMPFAIL;
	}
	while(<IN>) {
		print SENDMAIL $_;
	}
	close(IN);
	# close() waits for sendmail. If it failed, ask Postfix to retry later
	# instead of reporting success and losing the mail.
	if (!close(SENDMAIL)) {
		syslogOutput("deliverMail: $sendmailPath failed (" . ($! ? $! : "exit status " . ($? >> 8)) . "), mail deferred");
		cleanup();
		exit EX_TEMPFAIL;
	}
}

#
# Send Syslog message using the defined facility
#
sub syslogOutput {
        my $msg = shift or return(0);
	openlog($syslogProgram, 'pid', $syslogFacility);
	syslog('info', '%s', $msg);
	closelog();
}

# 
# Load & validate the configuration from provided XML file
#
sub readConfigFile {
        my $configFile = shift || return 0;
	my $xml = XML::XPath->new(filename => "$configFile");
	my $buff;
	
	# Core Parameters
	my $nodes = $xml->find('/cuckoomx/core');
	foreach my $node ($nodes->get_nodelist) {
		# "yes" or "1" turns an option on, anything else turns it off.
		$buff		= $node->find('process-zip')->string_value;
		$processZip	= (lc($buff) eq "yes" || $buff eq "1") ? 1 : 0;
		$buff           = $node->find('process-rar')->string_value;
		$processRar	= (lc($buff) eq "yes" || $buff eq "1") ? 1 : 0;
		$buff           = $node->find('process-url')->string_value;
		$processUrl	= (lc($buff) eq "yes" || $buff eq "1") ? 1 : 0;
		$outputDir	= $node->find('outputdir')->string_value;
	}

	# Cuckoo Parameters
	$nodes = $xml->find('/cuckoomx/cuckoo');
	foreach my $node ($nodes->get_nodelist) {
		$cuckooApiUrl	= $node->find('api-url')->string_value || $cuckooApiUrl;
		$cuckooApiToken	= $node->find('api-token')->string_value || $cuckooApiToken;
		$cuckooApiToken	= "" if ($cuckooApiToken =~ /^YOUR_API_TOKEN_HERE$/);
		# Elements missing in an older config keep their defaults
		$cuckooVM	= $node->find('guest')->string_value   if $node->find('guest')->size;
		$taskRoute	= $node->find('route')->string_value   if $node->find('route')->size;
		$taskOptions	= $node->find('options')->string_value if $node->find('options')->size;
		foreach my $v ($cuckooVM, $taskRoute, $taskOptions) { $v =~ s/^\s+|\s+$//g; }
	}

	# Logging Parameters
	$nodes = $xml->find('/cuckoomx/logging');
	foreach my $node ($nodes->get_nodelist) {
		$syslogFacility	= $node->find('syslogfacility')->string_value;
		$sendmailPath	= $node->find('sendmailpath')->string_value;
		$notifyEmail	= $node->find('notify')->string_value;
	}

	# Ignore MIME-types
	$nodes = $xml->find('/cuckoomx/ignore-mime/mime-type/text()');
	foreach my $node ($nodes->get_nodelist) {
		$buff = $node->string_value;
		push(@ignoreMimes, $buff);
	}

	# Ignore URLs
	$nodes = $xml->find('/cuckoomx/ignore-url/url/text()');
	foreach my $url ($nodes->get_nodelist) {
		$buff = $url->string_value;
		push(@ignoreURLs, $buff);
	}
	return 1;
}
