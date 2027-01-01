{{#
  traffic_document - запись служебного документа vpnbot с проверкой версии.
  POST /shm/v1/template/traffic_document, только администратор.

  Документ один на бренд и записывается целиком. Если после чтения его изменила
  другая копия бота, ответ conflict: бот перечитает документ и повторит
  изменение. Без этого копии затирали бы заказы и настройки друг друга.

  Запрос: name, version (прочитанная; 0 - документа не было), data - строка
  JSON, где version на единицу больше. Ответ: { result: saved | conflict |
  locked | denied | bad_request }.
#}}
{{ BLOCK save;
   p = request.params;
   IF !user.is_admin; res = { result = 'denied' }; RETURN; END;
   IF !p.name.match('^vpnbot_(auto|notify)_[a-z0-9]+$') || !p.version.defined || !p.data; res = { result = 'bad_request' }; RETURN; END;
   # Записи ещё может не быть, поэтому блокируется строка учётной записи бота.
   IF !user.lock('timeout', 10); res = { result = 'locked' }; RETURN; END;
   now = 0;
   FOREACH row IN user.srv('storage').items(where = { name = p.name }).pluck('pairs');
     now = -1;
     IF row.data; text = row.data; old = text.match('^\{"version":(\d+),'); IF old; now = old.0; END; END;
   END;
   IF now != p.version; res = { result = 'conflict', version = now }; RETURN; END;
   CALL storage.save(p.name, p.data);
   res = { result = 'saved' };
END }}
{{ PROCESS save }}
{{ toJson(res) }}
