'use strict';

import * as migration from 'luci.dashboard.migration';
import * as api from 'luci.dashboard.api';

let methods = api.make_methods();
// Check once at plugin load, not on every refresh. Postinst reloads rpcd only
// after activation, so an early SDK/service reload cannot run a mixed runtime.
if (migration.blocked()) {
	for (let method in values(methods))
		method.call = function() {
			return { ok: false, busy: true, error: 'Dashboard package migration is in progress', retry_ms: 500 };
		};
}
return { dashboard: methods };
