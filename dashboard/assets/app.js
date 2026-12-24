const socketPath = document.documentElement.dataset.liveSocket;
const csrfToken = document.querySelector("meta[name='csrf-token']").content;

new LiveView.LiveSocket(socketPath, Phoenix.Socket, {
  params: { _csrf_token: csrfToken },
  hooks: { RuntimeMap },
}).connect();
