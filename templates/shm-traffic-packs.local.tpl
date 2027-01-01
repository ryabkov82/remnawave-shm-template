{{#
  traffic_packs - пакеты дополнительного трафика. Локальный шаблон SHM
  (transport=local) для событий CREATE и REMOVE категории пакета.

  Лимит подписки = лимит тарифа + объём действующих пакетов
                   + израсходованная часть отменённых пакетов периода.

  REMOVE до конца периода - отмена, два запуска одной задачи:
  1) settings.cancel_started: лимит до отмены и расход. Задача отвечает FAIL,
     SHM фиксирует запись и повторяет задачу;
  2) лимит уменьшается на неизрасходованную часть. Деньги возвращаются только
     после ответа панели, вместе с записью settings.cancel: SHM сохраняет всё,
     что сделала задача, одной транзакцией. Если запуск прервался между панелью
     и SHM, следующий увидит уменьшенный лимит и вернёт деньги за ту же часть.

  Расход берётся из счётчика периода. Если его сбросили вручную уже после
  выдачи пакета, расход считается по счётчику за всё время: его значение
  записано при выдаче в settings.granted.

  CREATE, который выдать уже нельзя (период закончился, подписка не работает,
  списана не та сумма, срок услуги не применился), возвращает всю оплату:
  settings.cancel с not_granted.

  REMOVE после конца периода ждёт сброса счётчика панелью и снимает пакет.
  Для отменённого пакета он же снимает оставленную израсходованную часть.

  Основная подписка блокируется строкой user_services: spool держит ту же
  блокировку, пока выполняет её события, поэтому лимит не пишут двое.

  Настройки события: template_id, transport=local, server_id (сервер, в
  settings.remnawave которого заданы api и token).
#}}
{{ USE date }}
{{ BLOCK num; IF v; v.replace('[^0-9]', '').substr(0, 14); ELSE; 0; END; END }}
{{# Секунды из даты-строки. date.format читает строку по поясу SHM, поэтому
    для дат UTC прибавляется zone. #}}
{{ BLOCK sec; date.format(v.replace('[TZ]', ' '), '%s'); END }}
{{# Возврат free байт пакета. Один раз: после записи settings.cancel не вызывается. #}}
{{ BLOCK give_back;
   cents = self_paid * 100;
   cents = cents FILTER format('%.0f');
   back = free == addon ? cents : (cents * free) div addon;
   money = back / 100;
   money = money FILTER format('%.2f');
   CALL us.settings({ cancel = { kept_bytes = addon - free, used_bytes = used, refund = money, reason = why, not_granted = not_granted, at = date.format(date.now, '%Y-%m-%dT%H:%M:%SZ', gmt = 1) } }).settings_save;
   IF back > 0;
     CALL user.pays.add('money', money, 'pay_system_id', 'traffic_pack_refund', 'uniq_key', 'traffic_pack_refund_' _ self,
       'comment', { user_service_id = self, returned_bytes = free, reason = why });
     CALL user.set_balance('balance', money);
   END;
END }}
{{ BLOCK packs }}
{{ s = us.settings;
   parent_id = s.parent_user_service_id;
   addon = s.addon_bytes;
   ends = INCLUDE num v = s.period_ends_at;
   now = date.format(date.now, '%Y%m%d%H%M%S', gmt = 1);
   IF !(parent_id > 0) || !(addon > 0) || !(ends > 0);
     res = { status = STUCK, error = 'bad_settings' }; RETURN;
   END;

   v = date.format(date.now, '%Y-%m-%d %H:%M:%S', gmt = 1); zone = INCLUDE sec; zone = date.now - zone;
   v = s.period_ends_at; till = INCLUDE sec; till = till + zone;
   expire = 0;
   IF us.get_expire; v = us.get_expire; expire = INCLUDE sec; END;

   parent = user.srv('us', '_id', parent_id);
   IF !parent || parent.get_user_id != us.get_user_id;
     res = { status = STUCK, error = 'parent_not_owned' }; RETURN;
   END;
   IF !parent.lock; res = { status = FAIL, error = 'parent_locked' }; RETURN; END;
   IF parent.get_status == 'PROGRESS';
     res = { status = FAIL, error = 'parent_in_progress' }; RETURN;
   END;

   addon_ids = []; base = 0; allowed = 0;
   FOREACH svc IN services.items;
     IF svc.settings.traffic_addon;
       addon_ids.push(svc.service_id);
       IF svc.service_id == us.get_service_id;
         FOREACH id IN svc.settings.traffic_addon.parent_service_ids; IF id == parent.get_service_id; allowed = 1; END; END;
       END;
     END;
     IF svc.service_id == parent.get_service_id; base = svc.settings.remnawave.traffic_limit_bytes; END;
   END;
   IF !(base > 0); res = { status = STUCK, error = 'parent_unlimited' }; RETURN; END;

   paid = {};
   FOREACH w IN user.wd.items(where = { service_id = addon_ids }).pluck('pairs');
     IF w.withdraw_date; key = w.user_service_id; paid.$key = w.total; END;
   END;
   self = us.id;
   self_paid = paid.$self;

   conf = server(task.event_settings.server_id).settings.remnawave;
   IF !conf.api || !conf.token; res = { status = STUCK, error = 'panel_not_configured' }; RETURN; END;
   auth = { Authorization = 'Bearer ' _ conf.token };
   r = http.get(conf.api _ '/api/users/by-username/us_' _ parent_id, headers = auth, full_response = 1);
   panel = r.body.response;
   IF r.http_code == 404 && event_name == 'REMOVE' && parent.get_status == 'REMOVED';
     res = { status = SUCCESS, message = 'parent_absent' }; RETURN;
   END;
   IF r.http_code != 200 || panel.username != 'us_' _ parent_id || !panel.trafficLimitBytes.defined;
     res = { status = FAIL, error = 'panel_unavailable', code = r.http_code }; RETURN;
   END;
   limit = panel.trafficLimitBytes;
   used = panel.userTraffic.usedTrafficBytes.defined ? panel.userTraffic.usedTrafficBytes : panel.usedTrafficBytes;
   life = panel.userTraffic.lifetimeUsedTrafficBytes;
   reset = INCLUDE num v = panel.lastTrafficResetAt;

   # Пакет действует до конца периода, а после него - пока панель не сбросила счётчик.
   others = 0; ended = 0; busy = 0;
   # gaps: на сколько лимит может быть меньше полного из-за соседних пакетов,
   # которые ещё выдаются. Любое другое значение выставлено не шаблонами.
   gaps = [0];
   FOREACH row IN user.services.items(where = { service_id = addon_ids, status = 'ANY' }).pluck('pairs');
     key = row.user_service_id;
     NEXT IF key == self || row.settings.parent_user_service_id != parent_id || !paid.$key;
     part = row.settings.cancel ? row.settings.cancel.kept_bytes : row.settings.addon_bytes;
     row_ends = INCLUDE num v = row.settings.period_ends_at;
     IF now < row_ends || reset < row_ends;
       others = others + part;
       IF row.status == 'PROGRESS' && !row.settings.cancel;
         IF row.settings.cancel_started; busy = 1;
         ELSE; more = []; FOREACH gap IN gaps; more.push(gap + part); END; CALL gaps.import(more);
         END;
       END;
     ELSIF row_ends == ends;
       ended = ended + part;
     END;
   END;
   without = base + others;
   full = without + addon;
   known = 0;
   FOREACH gap IN gaps; IF limit == full - gap; known = 1; END; END;
   # Соседняя отмена меняет лимит, её нужно дождаться.
   IF busy && (event_name == 'CREATE' || (now < ends && !s.cancel));
     res = { status = FAIL, error = 'neighbour_cancel' }; RETURN;
   END;

   IF event_name == 'CREATE';
     IF !self_paid; res = { status = FAIL, error = 'payment_not_confirmed' }; RETURN; END;
     IF s.cancel; res = { status = SUCCESS, message = 'refunded', refund = s.cancel.refund }; RETURN; END;
     why = '';
     agreed = s.expected_amount * 100; agreed = agreed FILTER format('%.0f');
     charged = self_paid * 100; charged = charged FILTER format('%.0f');
     IF agreed != charged; why = 'amount_mismatch';
     ELSIF !allowed; why = 'parent_not_allowed';
     ELSIF expire > till + 120 || expire + 120 < till; why = 'end_date_not_applied';
     # Ниже причины, которые могли появиться уже после выдачи: её видно по лимиту.
     ELSIF now >= ends; IF limit < full + ended; why = 'period_closed'; END;
     ELSIF parent.get_status != 'ACTIVE'; IF limit < full; why = 'parent_not_active'; END;
     END;
     IF why;
       free = addon; not_granted = 1;
       INCLUDE give_back;
       s = us.settings;
       res = { status = SUCCESS, message = 'refunded', reason = why, refund = s.cancel.refund }; RETURN;
     END;
     IF now >= ends; res = { status = SUCCESS, message = 'applied', limit = limit }; RETURN; END;
     target = full;
     IF limit != full;
       # Без этого пакета и, возможно, без соседних.
       known = 0; FOREACH gap IN gaps; IF limit == without - gap; known = 1; END; END;
       IF !known; res = { status = STUCK, error = 'limit_conflict', limit = limit, expected = without }; RETURN; END;
     END;
   ELSIF event_name == 'REMOVE';
     IF !self_paid; res = { status = SUCCESS, message = 'unpaid' }; RETURN; END;
     IF now < ends;
       IF s.cancel;
         target = limit;
       ELSE;
         IF !used.defined; res = { status = FAIL, error = 'usage_unknown' }; RETURN; END;
         given = s.granted; again = 0;
         IF given;
           since = INCLUDE num v = given.at; again = reset > since;
         ELSIF reset;
           v = us.get_created; since = INCLUDE sec; v = panel.lastTrafficResetAt; at = INCLUDE sec;
           again = at + zone > since;
         END;
         IF again;
           IF !given.lifetime_bytes.defined || !life.defined || life < given.lifetime_bytes;
             res = { status = STUCK, error = 'usage_reset' }; RETURN;
           END;
           used = given.used_bytes + life - given.lifetime_bytes;
         END;
         free = full - used;
         IF free < 0; free = 0; END;
         IF free > addon; free = addon; END;
         begun = s.cancel_started;
         IF !begun || (limit == full && begun.limit_bytes != full);
           IF !known; res = { status = STUCK, error = 'limit_conflict', limit = limit, expected = full }; RETURN; END;
           CALL us.settings({ cancel_started = { limit_bytes = limit, used_bytes = used, free_bytes = free, at = date.format(date.now, '%Y-%m-%dT%H:%M:%SZ', gmt = 1) } }).settings_save;
           res = { status = FAIL, error = 'cancel_started' }; RETURN;
         END;
         before = begun.limit_bytes;
         IF limit != before;
           # Лимит уже уменьшен, но прошлый запуск не дошёл до записи в SHM.
           free = before - limit;
           IF free < 0 || free > addon; res = { status = STUCK, error = 'limit_conflict', limit = limit, expected = before }; RETURN; END;
         END;
         target = before - free;
       END;
     ELSE;
       # Отмену не успели начать до конца периода: расход уже сброшен.
       IF !s.cancel && s.cancel_started;
         # Отмену начали вовремя. Расход уже мог обнулиться, считаем по записанному.
         free = s.cancel_started.free_bytes;
         used = s.cancel_started.used_bytes; why = 'cancelled';
         INCLUDE give_back;
         s = us.settings;
       ELSIF !s.cancel && expire && expire + 300 < till;
         res = { status = STUCK, error = 'cancel_missed' }; RETURN;
       END;
       # NO_RESET сбрасывает основной шаблон при новой оплате. Пока подписка
       # заблокирована, сброса не будет, а незавершённая задача пакета не даёт
       # SHM её разблокировать.
       IF reset < ends && !(panel.trafficLimitStrategy == 'NO_RESET' && parent.get_status == 'BLOCK');
         res = { status = FAIL, error = 'reset_not_confirmed' }; RETURN;
       END;
       target = without;
       # Лимит, выставленный вручную, не меняем.
       IF limit > target + addon + ended;
         res = { status = SUCCESS, message = 'limit_kept', limit = limit }; RETURN;
       END;
       IF limit < target; target = limit; END;
     END;
   ELSE;
     res = { status = STUCK, error = 'unexpected_event' }; RETURN;
   END;

   IF limit != target;
     body = '{"username":"us_' _ parent_id _ '","trafficLimitBytes":' _ target _ '}';
     r = http.patch(conf.api _ '/api/users', headers = auth, content = body, full_response = 1);
     IF r.http_code != 200 || r.body.response.trafficLimitBytes != target;
       res = { status = FAIL, error = 'panel_rejected', code = r.http_code }; RETURN;
     END;
   END;
   IF event_name == 'CREATE' && !s.granted && used.defined && life.defined;
     CALL us.settings({ granted = { used_bytes = used, lifetime_bytes = life, at = date.format(date.now, '%Y-%m-%dT%H:%M:%SZ', gmt = 1) } }).settings_save;
   END;
   IF event_name == 'REMOVE' && now < ends && !s.cancel;
     why = 'cancelled';
     INCLUDE give_back;
     # Израсходованная часть остаётся в лимите только до конца периода. Услуга
     # уже снята, других событий у неё не будет, поэтому снятие этой части
     # ставится сразу: та же задача, отложенная на 5 минут после конца периода.
     IF free < addon;
       CALL user.srv('spool').add('status', 'DELAYED', 'event', task.event, 'settings', { user_service_id = self },
         'executed', date.format(date.now, '%Y-%m-%d %H:%M:%S'), 'delayed', till - date.now + 300);
     END;
     s = us.settings;
   END;
   res = { status = SUCCESS, message = 'applied', limit = target, refund = s.cancel.refund };
}}
{{ END }}
{{ PROCESS packs }}
{{ CALL task.answer(res) }}
