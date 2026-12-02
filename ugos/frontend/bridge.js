import UGOSCore from '@ugreen-nas/core';
import cloudWindow from '@ugreen-nas/core/cloudWindow';

UGOSCore.init();

let pendingToken;
function getToken() {
  if (!pendingToken) {
    pendingToken = Promise.resolve()
      .then(() => cloudWindow.useCapacity('getThirdToken'))
      .then(info => info?.third_token)
      .catch(() => null)
      .finally(() => { pendingToken = undefined; });
  }
  return pendingToken;
}

window.usbBackupAPI = {
  platform: '绿联',
  async request(resource, options) {
    const token = await getToken();
    if (!token) {
      return new Response(JSON.stringify({ error: '请通过绿联云打开应用并登录管理员账号' }), {
        status: 401,
        headers: { 'Content-Type': 'application/json; charset=utf-8' }
      });
    }
    const headers = new Headers(options.headers);
    headers.set('Ugreen-Ttk', token);
    return fetch('/usbbackup-api/' + resource, { ...options, headers });
  }
};
