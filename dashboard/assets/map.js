// The hook of a map: draws its element's data-source with Pele, which it loads
// from data-script the first time a page shows a map.
(() => {
  let loading;

  const loadPele = (src) =>
    (loading ||= new Promise((resolve, reject) => {
      const script = document.createElement("script");
      script.src = src;
      script.nonce = document.querySelector("script[nonce]")?.nonce ?? "";
      script.onload = () => resolve(window.Pele);
      script.onerror = () => {
        loading = undefined;
        script.remove();
        reject(new Error(`couldn't load ${src}`));
      };
      document.head.append(script);
    }));

  // A call's answer ends in a cross when it failed. Unlike an arrow's head, that has no fill.
  const markFailed = (svg) => {
    for (const cross of svg.querySelectorAll(".pele-message .pele-marker:not([fill])")) {
      const { id } = cross.parentElement.dataset;
      for (const part of svg.querySelectorAll(`[data-id="${id}"]`)) part.classList.add("failed");
    }
  };

  // The boxes that Phantom.Dashboard.Flowchart links lead to other pages of the dashboard,
  // which LiveView opens as it does its own links.
  const patchLinks = (svg) => {
    for (const link of svg.querySelectorAll("a")) {
      link.dataset.phxLink = "patch";
      link.dataset.phxLinkState = "push";
      const lines = [...link.querySelectorAll("tspan")].map((line) => line.textContent);
      if (lines.length) link.setAttribute("aria-label", lines.join(" "));
    }
  };

  // A content security policy with nonces blocks style attributes in markup,
  // but not styles that a script sets.
  const sanitize = (svg) => {
    const template = document.createElement("template");
    template.innerHTML = svg.replaceAll(' style="', ' data-style="');
    const node = document.importNode(template.content, true).firstElementChild;

    for (const element of [node, ...node.querySelectorAll("[data-style]")]) {
      element.style.cssText = element.dataset.style ?? "";
      element.removeAttribute("data-style");
    }
    markFailed(node);
    patchLinks(node);
    return node;
  };

  // Pele's own zoom buttons need style attributes too, so the page has its own.
  const options = {
    fontSize: 14,
    images: false,
    linkSchemes: [],
    sanitize,
    zoom: { always: true, controls: false },
  };

  window.RuntimeMap = {
    mounted() {
      this.drawing = this.el.firstElementChild;

      this.el.addEventListener("click", ({ target }) => {
        const by = target.closest("[data-zoom]")?.dataset.zoom;
        const zoom = this.diagram?.zoom;
        if (!by || !zoom) return;
        by === "reset" ? zoom.reset() : zoom.zoomBy(Number(by));
      });

      this.draw();
    },

    updated() {
      this.draw();
    },

    destroyed() {
      this.diagram?.destroy();
    },

    async draw() {
      this.drawing.setAttribute("aria-label", this.el.dataset.label);

      try {
        const pele = await loadPele(this.el.dataset.script);
        const source = this.el.dataset.source;

        if (!this.el.isConnected) return;
        if (!this.diagram) this.diagram = pele.mount(this.drawing, source, options);
        else if (this.diagram.source !== source) this.diagram.update(source);
      } catch {
        this.drawing.textContent = "Couldn't load the map.";
      }
    },
  };
})();
