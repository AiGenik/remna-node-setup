#!/usr/bin/env bash

psiphon_profile() {
    local arg ru=no google_sorry=no
    local -a profile_scope=()
    for arg in "$@"; do
        case "$arg" in
            --ru) ru=yes ;;
            --google-sorry) google_sorry=yes ;;
            *) profile_scope+=("$arg") ;;
        esac
    done
    [[ ${#profile_scope[@]} -le 1 && ${profile_scope[0]-} != -* ]] ||
        { fail 'Использование: psiphon profile [all|IP] [--ru] [--google-sorry]'; return 2; }
    _psiphon_profile_build "${profile_scope[0]-}" "$ru" '' "$google_sorry"
}

_psiphon_profile_build() {
    local requested=$1 ru=$2 google_sorry=${4:-no} default address='' prefix outbound local_ip_json='null'
    outbound=$(psiphon_outbound "${3-}") || return
    if [[ -z $requested ]]; then
        if [[ $UI_INTERACTIVE == yes ]]; then
            default=$(ip -4 route get 1.1.1.1 2>/dev/null |
                awk '{ for (i=1; i<NF; i++) if ($i == "src") { print $(i+1); exit } }') || default=
            info '  Введите «all», чтобы правило работало на всех нодах (включая новые),'
            info "  либо IP конкретной ноды${default:+ (текущий: $default)}."
            requested=$(prompt '  Ноды для шаблона [all] →' 'all') || return
        else
            requested=all
        fi
    fi
    if [[ ${requested,,} != all ]]; then
        address=$(normalize_ips "$requested") || return
        if [[ -z $address || $address == *' '* ]]; then
            fail 'Укажите «all» или один IP ноды для правила в общем профиле.'
            return 1
        fi
        prefix=32
        if [[ $address == *:* ]]; then prefix=128; fi
        local_ip_json=$(jq -Rn --arg ip "$address/$prefix" '[$ip]')
    fi
    jq -n --argjson local_ip "$local_ip_json" --argjson socks "$outbound" --arg ru "$ru" --arg google_sorry "$google_sorry" '
        def scope: if $local_ip != null then . + {localIP: $local_ip} else . end;
        [
            "geosite:youtube",
            "domain:youtube.com",
            "domain:googlevideo.com",
            "domain:ytimg.com",
            "domain:youtu.be",
            "domain:yt.be",
            "domain:youtube-nocookie.com",
            "domain:yt3.ggpht.com"
        ] as $youtube_domains
        | [
            "geosite:google-gemini",
            "domain:gemini.google.com",
            "domain:aistudio.google.com",
            "domain:generativelanguage.googleapis.com",
            "domain:geminiweb-pa.clients.google.com",
            "domain:geminiweb-pa.clients6.google.com",
            "domain:gemini.gstatic.com",
            "domain:alkalimakersuite-pa.clients6.google.com",
            "domain:waa-pa.clients6.google.com",
            "domain:proactivebackend-pa.googleapis.com",
            "domain:robinfrontend-pa.googleapis.com",
            "domain:geller-pa.googleapis.com",
            "domain:aisandbox-pa.googleapis.com",
            "domain:daily-cloudcode-pa.googleapis.com",
            "domain:daily-cloudcode-pa.sandbox.googleapis.com",
            "domain:autopush-cloudcode-pa.googleapis.com",
            "domain:staging-cloudcode-pa.googleapis.com",
            "domain:cloudcode-pa.googleapis.com",
            "domain:cloudaicompanion.googleapis.com",
            "domain:aicode.googleapis.com",
            "domain:businessaicode.googleapis.com",
            "domain:antigravity-pa.googleapis.com",
            "domain:content-developerprofiles-pa.googleapis.com",
            "domain:antigravity.google",
            "domain:notebooklm.google.com",
            "domain:labs.google",
            "domain:jules.google.com"
        ] as $domains
        | ({type: "field", ruleTag: "youtube-direct", domain: $youtube_domains, outboundTag: "DIRECT"}) as $yt_rule
        | ({type: "field", ruleTag: "gemini-psiphon-block-quic", domain: $domains,
            network: "udp", port: "443", outboundTag: "psiphon-quic-block"}
           + (if $local_ip != null then {localIP: $local_ip} else {} end)) as $quic_rule
        | ({type: "field", ruleTag: "gemini-psiphon-tcp", domain: $domains,
            network: "tcp", outboundTag: $socks.tag}
           + (if $local_ip != null then {localIP: $local_ip} else {} end)) as $tcp_rule
        | {
            outbounds: [
                {tag: "DIRECT", protocol: "freedom"},
                $socks,
                {tag: "psiphon-quic-block", protocol: "blackhole"}
            ],
            routing: {rules: ([$yt_rule, $quic_rule, $tcp_rule] +
                (if $google_sorry == "yes" then
                    ["full:www.google.com", "full:google.com"] as $hosts
                    | [
                        ({type: "field", ruleTag: "google-sorry-block-quic", domain: $hosts,
                          network: "udp", port: "443", outboundTag: "psiphon-quic-block"} | scope),
                        ({type: "field", ruleTag: "google-sorry-psiphon-tcp", domain: $hosts,
                          network: "tcp", outboundTag: $socks.tag} | scope)
                    ]
                 else [] end) +
                (if $ru == "yes" then
                    [{suffix: "domain", match: {domain: ["geosite:category-ru"]}},
                     {suffix: "ip", match: {ip: ["geoip:ru"]}}]
                    | map(. as $rule | [
                        ({type: "field", ruleTag: ("ru-psiphon-quic-" + $rule.suffix),
                          network: "udp", port: "443", outboundTag: "psiphon-quic-block"} + $rule.match | scope),
                        ({type: "field", ruleTag: ("ru-psiphon-tcp-" + $rule.suffix),
                          network: "tcp", outboundTag: $socks.tag} + $rule.match | scope)])
                    | add
                 else [] end))}
        }
    '
}

psiphon_choose_ru() {
    yes_no '  Добавить российские домены и IP в шаблон Psiphon?' n
}

psiphon_show_profile() {
    local fragment
    fragment=$(_psiphon_profile_build all "$2" "$1") || return
    if declare -F ui_ensure_scrollable >/dev/null; then ui_ensure_scrollable; fi
    ui_section 'Вставьте эти объекты в outbounds'
    info '  Переиспользуйте имеющийся прямой outbound. Сохраните его тег в правиле youtube-direct.'
    info '  Если psiphon-out уже есть, замените его целиком по шаблону.'
    jq '.outbounds' <<< "$fragment" || return
    ui_section 'Вставьте эти правила в routing.rules'
    info '  Поставьте их перед общим правилом. Обновите одноимённые правила и сохраните порядок шаблона.'
    info '  В общем профиле все ноды должны поддерживать выбранный выход. Для одной ноды используйте отдельный профиль.'
    jq '.routing.rules' <<< "$fragment"
}

psiphon_profile_merge() {
    local fragment
    fragment=$(psiphon_profile "$@") || return
    jq -e --argjson fragment "$fragment" '
        def direct_tag:
            ([.outbounds[] | select((.tag | ascii_downcase) == "direct") | .tag] | first) // "DIRECT";

        def matching($new):
            .ruleTag == $new.ruleTag or
            (($new.ruleTag | startswith("gemini-")) and .outboundTag == $new.outboundTag and .network == $new.network and
             ((.domain // []) | any(test("gemini|generativelanguage"; "i"))));

        def general_direct($tag):
            .outboundTag == $tag and
            ((keys - ["type", "ruleTag", "outboundTag", "network"]) | length) == 0 and
            ((.network // "tcp,udp") | test("^\\s*(tcp|udp)(\\s*,\\s*(tcp|udp))*\\s*$"));

        def order_psiphon_rules($tag; $rules):
            (map(general_direct($tag)) | index(true)) as $direct
            | if $direct == null then .
              else
                # Move rules only earlier. Each later rule sets the insertion point for its predecessor.
                reduce ($rules | reverse[]) as $new
                    ({rules: ., before: $direct};
                     (.rules | map(matching($new)) | index(true)) as $at
                     | if $at <= .before then .before = $at
                       else .before as $before
                         | .rules |= (.[:$before] + [.[$at]] + .[$before:$at] + .[$at + 1:])
                       end)
                | .rules
              end;

        if type != "object" or (.outbounds | type) != "array" or
            ((.routing.rules // []) | type) != "array"
        then error("Передайте JSON профиля Remnawave с массивом outbounds.") else . end
        | direct_tag as $dtag
        | (.outbounds | map(select(.protocol == "blackhole") | .tag)) as $blackholes
        | ([.routing.rules[]? | select(.ruleTag == "google-sorry-block-quic") | .outboundTag
            | select(. as $tag | $blackholes | index($tag))] | first) as $sorry_quic
        | ($fragment.outbounds | map(if .tag == "DIRECT" then .tag = $dtag else . end)) as $outbounds
        | ($fragment.routing.rules | map(
            if .ruleTag == "youtube-direct" then .outboundTag = $dtag
            elif .ruleTag == "google-sorry-block-quic" and $sorry_quic != null then .outboundTag = $sorry_quic
            else . end
          )) as $rules
        | reduce $outbounds[] as $new (.;
            ([.outbounds[] | select(.tag == $new.tag)]) as $found
            | if ($found | length) == 0 then .outbounds += [$new]
              elif $new.tag == $dtag then .
              elif $new.tag == "psiphon-out" and $new.protocol == "freedom" and $found != [$new]
                then error("Конфликт psiphon-out. Для TUN замените выход в отдельном профиле ноды.")
              elif $found != [$new] and (
                ($found | length) > 1 or $found[0].protocol != $new.protocol or
                ($new.protocol == "socks" and
                 ($found[0].settings.address != $new.settings.address or $found[0].settings.port != $new.settings.port))
              ) then error("Конфликт outbound " + $new.tag + ". Проверьте общий профиль.")
              else . end
          )
        | .routing.rules = reduce ($rules | reverse[]) as $new ((.routing.rules // []);
            ([.[] | select(matching($new))] | length) as $count
            | if $count == 0 then
                ((map(general_direct($dtag)) | index(true)) // 0) as $at
                | .[:$at] + [$new] + .[$at:]
              elif $count > 1 then error("В профиле несколько правил " + $new.ruleTag + ".")
              else map(if matching($new) then
                if .outboundTag != $new.outboundTag or ((.network // "") != ($new.network // "")) or
                   ($new.network == "udp" and (.port | tostring) != ($new.port | tostring))
                    then error("Конфликт правила " + $new.ruleTag + ".")
                elif (($new.ruleTag | startswith("ru-")) and
                    ((($new | has("ip")) and .domain != null) or (($new | has("domain")) and .ip != null))) then
                    error("Конфликт назначения правила " + $new.ruleTag + ".")
                else (if ($new.ruleTag | startswith("ru-")) then
                        if ($new | has("ip")) then del(.domain) else del(.ip) end
                      else . end)
                    | . + ($new | {domain, ip} | with_entries(select(.value != null)))
                    | if ($new | has("localIP") | not) then del(.localIP)
                      elif has("localIP") then
                        if (.localIP | type) != "array" then error("Ожидался массив localIP.")
                        else .localIP |= reduce $new.localIP[] as $ip (.; if index($ip) then . else . + [$ip] end)
                        end
                      else . end
                end
              else . end) end
          )
        | .routing.rules |= order_psiphon_rules($dtag; $rules)
    '
}
