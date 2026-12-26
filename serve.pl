#!/usr/bin/perl
use strict; use warnings;
use IO::Socket::INET;

my $port = 29516;
my $root = '/root';
my $state_file = "$root/state.txt";

my $server = IO::Socket::INET->new(LocalPort=>$port, Type=>SOCK_STREAM, Reuse=>1, Listen=>64)
  or die "listen $port: $!";
$SIG{CHLD} = 'IGNORE';

# state lines: O id t name | R code seed world started host t | P code id name status score rank age title
sub esc { my $s=shift//''; $s =~ s/%/%25/g; $s =~ s/\t/%09/g; $s =~ s/\n/%0A/g; return $s; }
sub unesc { my $s=shift//''; $s =~ s/%09/\t/g; $s =~ s/%0A/\n/g; $s =~ s/%25/%/g; return $s; }
sub load_state {
  my $s = {online=>{}, rooms=>{}};
  if (open my $fh, '<', $state_file) {
    while (my $line = <$fh>) { chomp $line; my @f = split /\t/, $line;
      if ($f[0] eq 'O') { $s->{online}{$f[1]} = {t=>$f[2], name=>unesc($f[3])}; }
      elsif ($f[0] eq 'R') { $s->{rooms}{$f[1]} = {code=>$f[1], seed=>$f[2], world=>unesc($f[3]),
        started=>$f[4], host=>$f[5], t=>$f[6], public=>($f[7]//0), players=>{}}; }
      elsif ($f[0] eq 'P' && $s->{rooms}{$f[1]}) {
        $s->{rooms}{$f[1]}{players}{$f[2]} = {name=>unesc($f[3]), status=>$f[4],
          score=>($f[5] eq '' ? undef : $f[5]), rank=>unesc($f[6]),
          age=>($f[7] eq '' ? undef : $f[7]), title=>unesc($f[8])}; }
    }
    close $fh;
  }
  return $s;
}
sub save_state {
  my ($s) = @_;
  open my $fh, '>', "$state_file.tmp" or return;
  for my $id (keys %{$s->{online}}) { my $o=$s->{online}{$id};
    print $fh join("\t",'O',$id,$o->{t},esc($o->{name}))."\n"; }
  for my $code (keys %{$s->{rooms}}) { my $r=$s->{rooms}{$code};
    print $fh join("\t",'R',$code,$r->{seed},esc($r->{world}),$r->{started},$r->{host},$r->{t},$r->{public}//0)."\n";
    for my $id (keys %{$r->{players}}) { my $p=$r->{players}{$id};
      print $fh join("\t",'P',$code,$id,esc($p->{name}),$p->{status},
        defined $p->{score}?$p->{score}:'',esc($p->{rank}//''),
        defined $p->{age}?$p->{age}:'',esc($p->{title}//''))."\n"; } }
  close $fh;
  rename "$state_file.tmp", $state_file;
}
sub with_state {
  my ($fn) = @_;
  open my $lock, '>>', "$root/state.lock" or die $!;
  flock($lock, 2);
  my $s = load_state();
  my $now = time();
  for my $id (keys %{$s->{online}}) { delete $s->{online}{$id} if $now - $s->{online}{$id}{t} > 45; }
  for my $c (keys %{$s->{rooms}}) { delete $s->{rooms}{$c} if $now - ($s->{rooms}{$c}{t}//0) > 7200; }
  my $out = $fn->($s, $now);
  save_state($s);
  flock($lock, 8); close $lock;
  return $out;
}
sub jesc { my $s=shift//''; $s =~ s/\\/\\\\/g; $s =~ s/"/\\"/g; $s =~ s/\n/\\n/g; $s =~ s/\r/\\r/g; $s =~ s/\t/\\t/g; return $s; }
sub jstr { return '"'.jesc($_[0]).'"'; }
sub jnum { return defined $_[0] ? 0+$_[0] : 'null'; }
sub clean_name { my $n = shift // ''; $n =~ s/[<>&"']//g; $n = substr($n,0,16); return length $n ? $n : 'player'; }
sub room_json {
  my ($r) = @_;
  my @p = sort { ($b->{score}//-1) <=> ($a->{score}//-1) } values %{$r->{players}};
  my $players = join(',', map { '{"name":'.jstr($_->{name}).',"status":'.jstr($_->{status}).
    ',"score":'.jnum($_->{score}).',"rank":'.(defined $_->{rank} && length $_->{rank} ? jstr($_->{rank}) : 'null').
    ',"age":'.jnum($_->{age}).',"title":'.(defined $_->{title} && length $_->{title} ? jstr($_->{title}) : 'null').'}' } @p);
  return '{"code":'.jstr($r->{code}).',"seed":'.(0+$r->{seed}).',"world":'.jstr($r->{world}).
    ',"started":'.($r->{started}?1:0).',"host":'.jstr($r->{host}).',"players":['.$players.']}';
}
sub field_str { my ($body,$k)=@_; return $body =~ /"$k"\s*:\s*"((?:[^"\\]|\\.)*)"/ ? do { my $v=$1;
  $v =~ s/\\u([0-9a-fA-F]{4})/chr(hex($1))/ge;
  $v =~ s/\\n/\n/g; $v =~ s/\\(.)/$1/g;
  utf8::encode($v) if utf8::is_utf8($v); $v } : ''; }
sub field_num { my ($body,$k)=@_; return $body =~ /"$k"\s*:\s*(-?\d+(?:\.\d+)?)/ ? $1 : 0; }

while (my $c = $server->accept) {
  my $pid = fork();
  if (!defined $pid) { close $c; next; }
  if ($pid) { close $c; next; }
  close $server;
  $c->autoflush(1);
  my $req = '';
  my $deadline = time() + 10;
  while (time() < $deadline && $req !~ /\r\n\r\n/) {
    my $buf; my $n = sysread($c, $buf, 4096);
    last unless $n; $req .= $buf; last if length($req) > 65536;
  }
  my ($method, $path) = $req =~ /^(\S+)\s+(\S+)/;
  $path //= '/';
  my ($clen) = $req =~ /Content-Length:\s*(\d+)/i;
  my ($body) = $req =~ /\r\n\r\n(.*)$/s; $body //= '';
  while (defined $clen && length($body) < $clen && time() < $deadline) {
    my $buf; my $n = sysread($c, $buf, 4096); last unless $n; $body .= $buf;
  }
  my ($route, $query) = split /\?/, $path, 2;
  my %q; for my $kv (split /&/, $query // '') { my ($k,$v)=split /=/,$kv,2; $q{$k//''}=$v//''; }
  my $id = substr(field_str($body,'id'),0,64);
  my $name = clean_name(field_str($body,'name'));
  my $code_in = field_str($body,'code');

  my $respond = sub {
    my ($code, $type, $data) = @_;
    print $c "HTTP/1.1 $code OK\r\nContent-Type: $type\r\nContent-Length: ".length($data).
             "\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n$data";
  };
  my $jout = sub { $respond->(200, 'application/json; charset=utf-8', $_[0]); };

  eval {
    if ($route eq '/api/rooms') {
      my $out = with_state(sub { my ($s,$now)=@_;
        my @list;
        for my $code (keys %{$s->{rooms}}) { my $r=$s->{rooms}{$code};
          next unless $r->{public};
          my @ps = values %{$r->{players}};
          next if @ps && !grep { $_->{status} ne 'finished' } @ps;
          my $host_name = $r->{players}{$r->{host}} ? $r->{players}{$r->{host}}{name} : '';
          push @list, '{"code":'.jstr($code).',"world":'.jstr($r->{world}).
            ',"host_name":'.jstr($host_name).',"players":'.(scalar keys %{$r->{players}}).
            ',"started":'.($r->{started}?1:0).'}'; }
        return '{"rooms":['.join(',',@list).']}'; });
      $jout->($out);
    } elsif ($route eq '/api/heartbeat') {
      my $out = with_state(sub { my ($s,$now)=@_;
        $s->{online}{$id} = {t=>$now, name=>$name} if length $id;
        return '{"online":'.(scalar keys %{$s->{online}}).'}'; });
      $jout->($out);
    } elsif ($route eq '/api/room/create') {
      my $world = substr(field_str($body,'world'),0,32); my $pub = field_num($body,'public') ? 1 : 0;
      my $out = with_state(sub { my ($s,$now)=@_;
        my $code; do { $code = sprintf('%06d', int(rand(900000))+100000); } while ($s->{rooms}{$code});
        my $r = {code=>$code, seed=>int(rand(2000000000)), world=>$world,
                 started=>0, host=>$id, t=>$now, public=>$pub, players=>{}};
        $r->{players}{$id} = {name=>$name, status=>'waiting'};
        $s->{rooms}{$code} = $r;
        return room_json($r); });
      $jout->($out);
    } elsif ($route eq '/api/room/join') {
      my $out = with_state(sub { my ($s,$now)=@_;
        my $r = $s->{rooms}{$code_in} or return '{"error":"room_not_found"}';
        $r->{players}{$id} ||= {name=>$name, status=>'waiting'};
        $r->{players}{$id}{name} = $name;
        $r->{t} = $now;
        return room_json($r); });
      $jout->($out);
    } elsif ($route eq '/api/room/start' || $route eq '/api/room/restart') {
      my $out = with_state(sub { my ($s,$now)=@_;
        my $r = $s->{rooms}{$code_in} or return '{"error":"room_not_found"}';
        return '{"error":"not_host"}' unless ($r->{host}//'') eq $id && length $id;
        if ($route eq '/api/room/restart') {
          $r->{seed} = int(rand(2000000000)); $r->{started} = 0;
          for my $p (values %{$r->{players}}) { $p->{status}='waiting';
            $p->{score}=undef; $p->{rank}=''; $p->{age}=undef; $p->{title}=''; }
        } else {
          $r->{started} = 1;
          for my $p (values %{$r->{players}}) { $p->{status}='playing' if $p->{status} eq 'waiting'; }
        }
        $r->{t} = $now;
        return room_json($r); });
      $jout->($out);
    } elsif ($route eq '/api/room/finish') {
      my $score = field_num($body,'score'); my $age = field_num($body,'age');
      my $rank = substr(field_str($body,'rank'),0,8);
      my $title = substr(field_str($body,'title'),0,40);
      my $out = with_state(sub { my ($s,$now)=@_;
        my $r = $s->{rooms}{$code_in} or return '{"error":"room_not_found"}';
        my $p = $r->{players}{$id} ||= {name=>$name};
        $p->{status}='finished'; $p->{score}=0+$score; $p->{rank}=$rank;
        $p->{age}=0+$age; $p->{title}=$title; $r->{t}=$now;
        return room_json($r); });
      $jout->($out);
    } elsif ($route eq '/api/room/leave') {
      my $out = with_state(sub { my ($s,$now)=@_;
        my $r = $s->{rooms}{$code_in} or return '{"ok":1}';
        delete $r->{players}{$id};
        my @left = keys %{$r->{players}};
        my $all_done = @left && !grep { $r->{players}{$_}{status} ne 'finished' } @left;
        if (!@left || ($r->{host}//'') eq $id || $all_done) { delete $s->{rooms}{$code_in}; }
        return '{"ok":1}'; });
      $jout->($out);
    } elsif ($route eq '/api/room/state') {
      my $out = with_state(sub { my ($s,$now)=@_;
        my $r = $s->{rooms}{$q{code}//''} or return '{"error":"room_not_found"}';
        return room_json($r); });
      $jout->($out);
    } elsif ($route eq '/api/daily/submit') {
      my $date = substr(field_str($body,'date'),0,10); $date =~ s/[^0-9-]//g;
      my $score = field_num($body,'score'); my $age = field_num($body,'age');
      my $rank = substr(field_str($body,'rank'),0,8);
      my $title = substr(field_str($body,'title'),0,40);
      for ($rank,$title) { s/[\t\r\n]+/ /g; }
      if ($date =~ /^\d{4}-\d{2}-\d{2}$/) {
        if (open my $fh, '>>', "$root/daily.txt") {
          print $fh join("\t",$date,0+$score,$name,$rank,0+$age,$title,time()),"\n";
          close $fh;
        }
      }
      $jout->('{"ok":1}');
    } elsif ($route eq '/api/daily') {
      my $date = substr($q{date}//'',0,10); $date =~ s/[^0-9-]//g;
      my @rows;
      if (open my $fh, '<', "$root/daily.txt") {
        while (my $line=<$fh>) { chomp $line; my @f=split /\t/,$line;
          next unless ($f[0]//'') eq $date;
          push @rows, {score=>0+$f[1],name=>$f[2],rank=>$f[3],age=>0+$f[4],title=>$f[5]}; }
        close $fh;
      }
      @rows = sort { $b->{score} <=> $a->{score} } @rows;
      @rows = @rows[0..($#rows<49?$#rows:49)] if @rows;
      my $list = join(',', map { '{"name":'.jstr($_->{name}).',"score":'.$_->{score}.
        ',"rank":'.jstr($_->{rank}).',"age":'.$_->{age}.',"title":'.jstr($_->{title}).'}' } @rows);
      $jout->('{"date":'.jstr($date).',"list":['.$list.']}');
    } elsif ($route eq '/api/feedback') {
      my $type = substr(field_str($body,'type'),0,16);
      my $text = substr(field_str($body,'text'),0,2000);
      my $contact = substr(field_str($body,'contact'),0,64);
      my $version = substr(field_str($body,'version'),0,64);
      my $world = substr(field_str($body,'world'),0,32);
      $text =~ s/[\r\n]+/ /g; $type =~ s/[\r\n]+/ /g;
      $contact =~ s/[\r\n]+/ /g; $version =~ s/[\r\n]+/ /g; $world =~ s/[\r\n]+/ /g;
      if (length $text) {
        if (open my $fh, '>>', "$root/feedback.txt") {
          print $fh join("\t", time(), $type, $world, $version, $contact, $text), "\n";
          close $fh;
        }
      }
      $jout->('{"ok":1}');
    } else {
      if (open my $fh, '<', "$root/index.html") { local $/; my $data=<$fh>; close $fh;
        $respond->(200, 'text/html; charset=utf-8', $data // ''); }
      else { $respond->(404, 'text/plain', 'not found'); }
    }
  };
  if ($@) { eval { $jout->('{"error":"server_error"}'); }; }
  close $c;
  exit 0;
}
