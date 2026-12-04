#!/usr/bin/env perl
use strict;
use warnings;
use Template;
use JSON::PP qw(decode_json);
use IPC::Open2;

my $template_path = shift or die "usage: traffic_addon_tt.pl remnawave.tpl remnawave_traffic_addon.tpl\n";
my $addon_path = shift or die "addon template is required\n";
my $main = do { local $/; open my $fh, '<', $template_path or die $!; <$fh> };
my $addon = do { local $/; open my $fh, '<', $addon_path or die $!; <$fh> };
my ($match) = $main =~ /# BEGIN_TESTABLE addon_match\n(.*)\n# END_TESTABLE addon_match/s
    or die "addon match block is missing\n";
$match =~ s/^# //mg;
my ($parent_line) = $addon =~ /(\{\{ SET parent_catalog = \[\];.*toJson\(parent_catalog\) \}\})/
    or die "parent catalog expression is missing\n";

package Rows {
    sub new { bless { rows => $_[1] // [] }, $_[0] }
    sub items { $_[0]->{rows} }
    sub pluck { $_[0] }
}
package Svc {
    sub new { my ($class, %args) = @_; bless \%args, $class }
    sub settings { $_[0]->{settings} }
    sub service_id { $_[0]->{service_id} }
    sub category { $_[0]->{category} // '' }
    sub deleted { $_[0]->{deleted} || 0 }
}
package Catalog {
    sub new { bless { items => $_[1] }, $_[0] }
    sub items { $_[0]->{items} }
}
package User {
    sub new { bless {}, $_[0] }
    sub services { Rows->new([]) }
    sub wd { Rows->new([]) }
}

my $tt = Template->new(
    START_TAG => quotemeta('{{'),
    END_TAG   => quotemeta('}}'),
    STRICT    => 0,
) or die Template->error;

sub addon_service {
    my (%args) = @_;
    my $parents = $args{parents};
    Svc->new(
        service_id => $args{id},
        category   => $args{category},
        deleted    => $args{deleted} || 0,
        settings   => {
            traffic_addon => {
                brand                     => $args{brand},
                parent_category           => $args{parent_category},
                parent_service_ids        => $parents,
                bytes                     => $args{bytes} // 322122547200,
                strategy                  => $args{strategy} // 'MONTH',
                period                    => $args{period} // 'remnawave_monthly_reset',
                reset_cron                => $args{cron} // '20 0 1 * *',
                reset_timezone            => $args{tz} // 'UTC',
                max_purchases_per_period  => $args{max} // 1,
            },
        },
    );
}

sub parent_service {
    my ($id, $category, $bytes, $strategy) = @_;
    Svc->new(
        service_id => $id,
        category   => $category,
        settings   => {
            remnawave => {
                traffic_limit_bytes    => $bytes,
                traffic_limit_strategy => $strategy,
                bot                    => 'secret-bot-key',
            },
        },
    );
}

sub render_match {
    my ($event, $parent_id, $category, $strategy, @services) = @_;
    my $vars = {
        event_name => $event,
        services   => Catalog->new(\@services),
        user       => User->new,
        us         => {
            service_id => $parent_id,
            service    => {
                category => $category,
                settings => { remnawave => { traffic_limit_strategy => $strategy } },
            },
        },
        toJson => sub { JSON::PP->new->encode(shift) },
    };
    my $out = '';
    $tt->process(\$match, $vars, \$out) or die $tt->error;
    my $script = join "\n",
        'ADDON_MATCH_MODE=none',
        'ADDON_SERVICE_ID=',
        'ADDON_CATALOG_BYTES=',
        'ADDON_HISTORY_MODE=skip',
        $out,
        'printf "%s|%s|%s|%s\n" "$ADDON_MATCH_MODE" "$ADDON_SERVICE_ID" "$ADDON_CATALOG_BYTES" "$ADDON_HISTORY_MODE"';
    my $pid = open2(my $stdout, my $stdin, 'bash');
    print $stdin $script;
    close $stdin;
    my $got = do { local $/; <$stdout> };
    waitpid $pid, 0;
    die "bash failed\n$script\n" if $?;
    chomp $got;
    return $got;
}

sub expect {
    my ($name, $got, $want) = @_;
    die "$name: got [$got] want [$want]\n" if $got ne $want;
    print "ok $name\n";
}

my $vff = addon_service(id => 17, category => 'traffic-add-vff', brand => 'vff', parent_category => 'vpn-mz-test', parents => [3, 4, 5, 6]);
my $fc = addon_service(id => 18, category => 'traffic-add-fc', brand => 'fc', parent_category => 'vpn-mz-fc', parents => [10, 11, 12, 13, 16]);
my $gamma = addon_service(id => 21, category => 'traffic-gamma', brand => 'gamma', parent_category => 'vpn-gamma', parents => [31, 32]);
my $premium = parent_service(15, 'vpn-mz-fc', undef, undef);

expect('vff parent', render_match('ACTIVATE', 3, 'vpn-mz-test', 'MONTH', $vff, $fc), 'one|17|322122547200|read');
expect('fc promo', render_match('PROLONGATE', 16, 'vpn-mz-fc', 'MONTH', $vff, $fc), 'one|18|322122547200|read');
expect('fc service 10', render_match('ACTIVATE', 10, 'vpn-mz-fc', 'MONTH', $fc), 'one|18|322122547200|read');
expect('third brand', render_match('ACTIVATE', 31, 'vpn-gamma', 'MONTH', $vff, $fc, $gamma), 'one|21|322122547200|read');
expect('premium has no addon', render_match('ACTIVATE', 15, 'vpn-mz-fc', 'MONTH', $vff, $fc, $premium), 'unlinked|||read');
expect('non-month skips history', render_match('ACTIVATE', 16, 'vpn-mz-fc', 'NO_RESET', $fc), 'none|||skip');
expect('other event skips history', render_match('BLOCK', 3, 'vpn-mz-test', 'MONTH', $vff), 'none|||skip');

my $broken = addon_service(id => 19, category => 'traffic-add-fc', brand => 'fc', parent_category => 'vpn-mz-fc', parents => [10], strategy => 'WEEK');
expect('broken reference is ambiguous', render_match('ACTIVATE', 10, 'vpn-mz-fc', 'MONTH', $fc, $broken), 'ambiguous|||skip');
my $second = addon_service(id => 22, category => 'traffic-add-fc', brand => 'fc', parent_category => 'vpn-mz-fc', parents => [10, 11, 12, 13, 16]);
expect('two addons are ambiguous', render_match('ACTIVATE', 12, 'vpn-mz-fc', 'MONTH', $fc, $second), 'ambiguous|||skip');
my $foreign = addon_service(id => 23, category => 'traffic-gamma', brand => 'gamma', parent_category => 'vpn-other', parents => [31]);
expect('wrong parent category is ambiguous', render_match('ACTIVATE', 31, 'vpn-gamma', 'MONTH', $gamma, $foreign), 'ambiguous|||skip');
expect('unrelated addon is ignored', render_match('ACTIVATE', 3, 'vpn-mz-test', 'MONTH', $fc), 'unlinked|||read');
my $deleted = addon_service(id => 17, category => 'traffic-add-vff', brand => 'vff', parent_category => 'vpn-mz-test', parents => [3, 4, 5, 6], deleted => 1);
expect('deleted addon is ambiguous', render_match('PROLONGATE', 3, 'vpn-mz-test', 'MONTH', $deleted), 'ambiguous|||skip');
expect('empty catalog is unlinked', render_match('PROLONGATE', 3, 'vpn-mz-test', 'MONTH'), 'unlinked|||read');

my $parents = [
    parent_service(10, 'vpn-mz-fc', 322122547200, 'MONTH'),
    parent_service(15, 'vpn-mz-fc', undef, undef),
    parent_service(3, 'vpn-mz-test', 322122547200, 'MONTH'),
];
my $catalog_out = '';
$tt->process(\$parent_line, {
    services => Catalog->new($parents),
    us => {
        service => {
            settings => { traffic_addon => { parent_service_ids => [10, 11, 12, 13, 16] } },
        },
    },
    toJson => sub { JSON::PP->new->canonical->encode(shift) },
}, \$catalog_out) or die $tt->error;
die "parent catalog leaked bot key: $catalog_out\n" if $catalog_out =~ /bot/;
my $rows = decode_json($catalog_out);
die "parent catalog must contain only service 10\n" if @$rows != 1 || $rows->[0]{service_id} != 10;
die "parent catalog fields\n" if $rows->[0]{category} ne 'vpn-mz-fc' || $rows->[0]{traffic_limit_bytes} != 322122547200;
foreach my $key (keys %{$rows->[0]}) {
    die "unexpected parent field $key\n" if $key !~ /^(service_id|category|traffic_limit_bytes|traffic_limit_strategy)$/;
}
print "ok parent catalog is limited to safe fields\n";
