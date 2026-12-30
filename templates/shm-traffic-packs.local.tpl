{{#
  traffic_packs - пакеты дополнительного трафика. Локальный шаблон SHM
  (transport=local) для событий CREATE и REMOVE категории пакета.

  Лимит подписки = лимит тарифа + объём действующих пакетов
                   + израсходованная часть отменённых пакетов периода.

  REMOVE до конца периода - отмена. Неизрасходованная часть пакета снимается
  с лимита, и за неё на баланс возвращается доля цены. Расход фиксируется один
  раз в settings.cancel. SHM сохраняет записи и при неудачной задаче, поэтому
  повтор видит settings.cancel и деньги второй раз не возвращает.

  REMOVE после конца периода ждёт сброса счётчика панелью и снимает пакет.
  Для отменённого пакета он же снимает оставленную израсходованную часть.

  Основная подписка блокируется строкой user_services: spool держит ту же
  блокировку, пока выполняет её события, поэтому лимит не пишут двое.

  Настройки события: template_id, transport=local, server_id (сервер, в
  settings.remnawave которого заданы api и token).
#}}
{{ USE date }}
{{ BLOCK num; IF v; v.replace('[^0-9]', '').substr(0, 14); ELSE; 0; END; END }}
{{ BLOCK packs }}
{{ s = us.settings;
   parent_id = s.parent_user_service_id;
   addon = s.addon_bytes;
   ends = INCLUDE num v = s.period_ends_at;
   now = date.format(date.now, '%Y%m%d%H%M%S', gmt = 1);
   IF !(parent_id > 0) || !(addon > 0) || !(ends > 0);
     res = { status = STUCK, error = 'bad_settings' }; RETURN;
   END;

   parent = user.srv('us', '_id', parent_id);
   IF !parent || parent.get_user_id != us.get_user_id;
     res = { status = STUCK, error = 'parent_not_owned' }; RETURN;
   END;
   IF !parent.lock; res = { status = FAIL, error = 'parent_locked' }; RETURN; END;
   IF parent.get_status == 'PROGRESS';
     res = { status = FAIL, error = 'parent_in_progress' }; RETURN;
   END;

   addon_ids = []; base = 0;
   FOREACH svc IN services.items;
     IF svc.settings.traffic_addon; addon_ids.push(svc.service_id); END;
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
   reset = INCLUDE num v = panel.lastTrafficResetAt;

   # Пакет действует до конца периода, а после него - пока панель не сбросила счётчик.
   others = 0; waiting = 0; ended = 0;
   FOREACH row IN user.services.items(where = { service_id = addon_ids, status = 'ANY' }).pluck('pairs');
     key = row.user_service_id;
     NEXT IF key == self || row.settings.parent_user_service_id != parent_id || !paid.$key;
     part = row.settings.cancel ? row.settings.cancel.kept_bytes : row.settings.addon_bytes;
     row_ends = INCLUDE num v = row.settings.period_ends_at;
     IF now < row_ends || reset < row_ends;
       others = others + part;
       IF row.status == 'PROGRESS' && !row.settings.cancel; waiting = waiting + part; END;
     ELSIF row_ends == ends;
       ended = ended + part;
     END;
   END;
   without = base + others;

   IF event_name == 'CREATE';
     IF !self_paid; res = { status = FAIL, error = 'payment_not_confirmed' }; RETURN; END;
     IF parent.get_status != 'ACTIVE'; res = { status = STUCK, error = 'parent_not_active' }; RETURN; END;
     IF now >= ends; res = { status = STUCK, error = 'period_closed' }; RETURN; END;
     target = without + addon;
     # Допустим лимит без этого пакета и без соседних, которые ещё выдаются.
     IF limit > target || limit < without - waiting;
       res = { status = STUCK, error = 'limit_conflict', limit = limit, expected = without }; RETURN;
     END;
   ELSIF event_name == 'REMOVE';
     IF !self_paid; res = { status = SUCCESS, message = 'unpaid' }; RETURN; END;
     IF now < ends;
       IF !s.cancel;
         IF !used.defined; res = { status = FAIL, error = 'usage_unknown' }; RETURN; END;
         IF limit > without + addon || limit < without + addon - waiting;
           res = { status = STUCK, error = 'limit_conflict', limit = limit, expected = without + addon }; RETURN;
         END;
         free = without + addon - used;
         IF free < 0; free = 0; END;
         IF free > addon; free = addon; END;
         cents = self_paid * 100;
         cents = cents FILTER format('%.0f');
         back = (cents * free) div addon;
         money = back / 100;
         money = money FILTER format('%.2f');
         CALL us.settings({ cancel = { kept_bytes = addon - free, used_bytes = used, refund = money, at = date.format(date.now, '%Y-%m-%dT%H:%M:%SZ', gmt = 1) } }).settings_save;
         IF back > 0;
           CALL user.pays.add('money', money, 'pay_system_id', 'traffic_pack_refund', 'uniq_key', 'traffic_pack_refund_' _ self,
             'comment', { user_service_id = self, returned_bytes = free, reason = 'traffic pack cancelled' });
           CALL user.set_balance('balance', money);
         END;
         # Израсходованная часть остаётся в лимите только до конца периода. Услуга
         # уже снята, других событий у неё не будет, поэтому снятие этой части
         # ставится сразу: та же задача, отложенная на 5 минут после конца периода.
         IF free < addon;
           wait = date.format(s.period_ends_at.replace('[TZ]', ' '), '%s') - date.format(date.format(date.now, '%Y-%m-%d %H:%M:%S', gmt = 1), '%s') + 300;
           CALL user.srv('spool').add('status', 'DELAYED', 'event', task.event, 'settings', { user_service_id = self },
             'executed', date.format(date.now, '%Y-%m-%d %H:%M:%S'), 'delayed', wait);
         END;
         s = us.settings;
       END;
       target = without + s.cancel.kept_bytes;
     ELSE;
       # Отмену не успели обработать до конца периода: расход уже сброшен.
       IF !s.cancel && us.get_expire;
         removed = date.format(us.get_expire, '%Y%m%d%H%M%S', gmt = 1);
         IF removed < ends - 500; res = { status = STUCK, error = 'cancel_missed' }; RETURN; END;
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
   res = { status = SUCCESS, message = 'applied', limit = target, refund = s.cancel.refund };
}}
{{ END }}
{{ PROCESS packs }}
{{ CALL task.answer(res) }}
