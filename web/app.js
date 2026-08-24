/* ================================================================
   VGGT 3D Reconstruction Pipeline — Application Logic
   Talks to the FastAPI backend in server/main.py, which runs the real
   senior-main pipeline and streams stage progress over SSE.
   ================================================================ */

document.addEventListener('DOMContentLoaded', () => {
  // ── DOM References ──
  const navbar = document.getElementById('navbar');
  const navLinks = document.querySelectorAll('.nav-link');
  const navToggle = document.getElementById('nav-toggle');
  const navLinksContainer = document.getElementById('nav-links');
  const screens = document.querySelectorAll('.screen');

  // Home
  const heroStartBtn = document.getElementById('hero-start-btn');
  const heroLearnBtn = document.getElementById('hero-learn-btn');

  // Input
  const uploadZone = document.getElementById('upload-zone');
  const fileInput = document.getElementById('file-input');
  const previewGrid = document.getElementById('preview-grid');
  const uploadInfo = document.getElementById('upload-info');
  const imageCount = document.getElementById('image-count');
  const totalSize = document.getElementById('total-size');
  const clearBtn = document.getElementById('clear-btn');
  const refSizeInput = document.getElementById('ref-size');
  const startPipelineBtn = document.getElementById('start-pipeline-btn');

  // Processing
  const overallProgress = document.getElementById('overall-progress');
  const progressPercent = document.getElementById('progress-percent');
  const progressEta = document.getElementById('progress-eta');

  // Result
  const viewerBtns = document.querySelectorAll('.viewer-btn');
  const resultRestartBtn = document.getElementById('result-restart-btn');
  const resultDownloadBtn = document.getElementById('result-download-btn');

  // ── State ──
  let uploadedFiles = [];
  let currentJobId = null;
  let eventSource = null;

  // Real pipeline stages that report progress (Stage 6 — Evaluation — has no
  // implementation in senior-main and is always reported as "skipped").
  const REAL_STAGE_COUNT = 6;

  // ================================================================
  //  NAVIGATION
  // ================================================================
  function switchScreen(screenId) {
    screens.forEach(s => s.classList.remove('active'));
    navLinks.forEach(l => l.classList.remove('active'));

    const target = document.getElementById(`screen-${screenId}`);
    if (target) {
      target.classList.add('active');
      // Re-trigger animation
      target.style.animation = 'none';
      target.offsetHeight; // reflow
      target.style.animation = '';
    }

    const activeLink = document.querySelector(`.nav-link[data-screen="${screenId}"]`);
    if (activeLink) activeLink.classList.add('active');

    // Close mobile nav
    navLinksContainer.classList.remove('open');

    window.scrollTo({ top: 0, behavior: 'smooth' });
  }

  navLinks.forEach(link => {
    link.addEventListener('click', e => {
      e.preventDefault();
      const screen = link.dataset.screen;
      switchScreen(screen);
    });
  });

  // Mobile toggle
  navToggle.addEventListener('click', () => {
    navLinksContainer.classList.toggle('open');
  });

  // Scroll effect on navbar
  window.addEventListener('scroll', () => {
    navbar.classList.toggle('scrolled', window.scrollY > 20);
  });

  // Logo click → home
  document.getElementById('nav-logo').addEventListener('click', e => {
    e.preventDefault();
    switchScreen('home');
  });

  // ================================================================
  //  HOME SCREEN
  // ================================================================
  heroStartBtn.addEventListener('click', () => switchScreen('input'));
  heroLearnBtn.addEventListener('click', () => {
    document.getElementById('pipeline-overview').scrollIntoView({ behavior: 'smooth' });
  });

  // Animate pipeline steps on scroll
  const pipelineSteps = document.querySelectorAll('.pipeline-step');
  const observer = new IntersectionObserver((entries) => {
    entries.forEach((entry, i) => {
      if (entry.isIntersecting) {
        entry.target.style.animation = `fadeInUp 0.5s ${i * 0.08}s var(--ease-out) both`;
        observer.unobserve(entry.target);
      }
    });
  }, { threshold: 0.1 });

  pipelineSteps.forEach(step => observer.observe(step));

  // ================================================================
  //  INPUT SCREEN — Upload
  // ================================================================
  uploadZone.addEventListener('click', () => fileInput.click());

  uploadZone.addEventListener('dragover', e => {
    e.preventDefault();
    uploadZone.classList.add('dragover');
  });

  uploadZone.addEventListener('dragleave', () => {
    uploadZone.classList.remove('dragover');
  });

  uploadZone.addEventListener('drop', e => {
    e.preventDefault();
    uploadZone.classList.remove('dragover');
    handleFiles(e.dataTransfer.files);
  });

  fileInput.addEventListener('change', () => {
    handleFiles(fileInput.files);
    fileInput.value = '';
  });

  function handleFiles(fileList) {
    const validExts = ['.jpg', '.jpeg', '.png', '.bmp', '.tiff', '.webp', '.heic', '.heif'];

    Array.from(fileList).forEach(file => {
      const ext = '.' + file.name.split('.').pop().toLowerCase();
      if (validExts.includes(ext)) {
        uploadedFiles.push(file);
      }
    });

    renderPreviews();
  }

  function renderPreviews() {
    previewGrid.innerHTML = '';

    if (uploadedFiles.length === 0) {
      uploadInfo.style.display = 'none';
      return;
    }

    uploadedFiles.forEach((file, idx) => {
      const item = document.createElement('div');
      item.className = 'preview-item';
      item.style.animationDelay = `${idx * 0.05}s`;

      const img = document.createElement('img');
      img.src = URL.createObjectURL(file);
      img.alt = file.name;

      const removeBtn = document.createElement('button');
      removeBtn.className = 'remove-btn';
      removeBtn.innerHTML = '<i class="fas fa-times"></i>';
      removeBtn.addEventListener('click', e => {
        e.stopPropagation();
        uploadedFiles.splice(idx, 1);
        renderPreviews();
      });

      const name = document.createElement('span');
      name.className = 'preview-name';
      name.textContent = file.name;

      item.appendChild(img);
      item.appendChild(removeBtn);
      item.appendChild(name);
      previewGrid.appendChild(item);
    });

    // Info bar
    uploadInfo.style.display = 'flex';
    imageCount.textContent = `${uploadedFiles.length} image${uploadedFiles.length > 1 ? 's' : ''}`;
    const sizeMB = uploadedFiles.reduce((sum, f) => sum + f.size, 0) / (1024 * 1024);
    totalSize.textContent = `${sizeMB.toFixed(1)} MB`;
  }

  clearBtn.addEventListener('click', () => {
    uploadedFiles = [];
    renderPreviews();
  });

  // Start pipeline
  startPipelineBtn.addEventListener('click', () => {
    if (uploadedFiles.length === 0) {
      alert('Please upload at least one image before running the pipeline.');
      return;
    }
    switchScreen('processing');
    runPipeline();
  });

  // ================================================================
  //  PROCESSING SCREEN — real pipeline run over the API
  // ================================================================
  function resetStageCards() {
    for (let i = 1; i <= 7; i++) {
      const card = document.getElementById(`stage-${i}`);
      if (!card) continue;
      card.classList.remove('active', 'completed', 'skipped', 'error');
      card.querySelector('.status-indicator').className = 'status-indicator pending';
      card.querySelector('.mini-bar').style.width = '0%';
    }
    overallProgress.style.width = '0%';
    progressPercent.textContent = '0%';
    progressEta.textContent = 'Uploading images...';
  }

  async function runPipeline() {
    resetStageCards();

    const refSize = parseFloat(refSizeInput.value) || 14.0;

    const formData = new FormData();
    uploadedFiles.forEach(file => formData.append('files', file));
    formData.append('ref_size', refSize);

    let jobId;
    try {
      const res = await fetch('/api/jobs', { method: 'POST', body: formData });
      if (!res.ok) {
        const err = await res.json().catch(() => ({}));
        throw new Error(err.detail || `Upload failed (${res.status})`);
      }
      const data = await res.json();
      jobId = data.job_id;
    } catch (err) {
      progressEta.textContent = `Error: ${err.message}`;
      return;
    }

    currentJobId = jobId;
    progressEta.textContent = 'Starting pipeline...';
    listenToJob(jobId);
  }

  function listenToJob(jobId) {
    if (eventSource) eventSource.close();
    eventSource = new EventSource(`/api/jobs/${jobId}/events`);

    let completedStages = 0;

    eventSource.onmessage = e => {
      const ev = JSON.parse(e.data);

      if (ev.type === 'stage') {
        const card = document.getElementById(`stage-${ev.stage_id}`);
        if (card) {
          const indicator = card.querySelector('.status-indicator');
          const miniBar = card.querySelector('.mini-bar');

          if (ev.status === 'start') {
            card.classList.add('active');
            indicator.className = 'status-indicator active';
            progressEta.textContent = `Running: ${ev.name}...`;
          } else if (ev.status === 'done') {
            card.classList.remove('active');
            card.classList.add('completed');
            indicator.className = 'status-indicator completed';
            miniBar.style.width = '100%';
            completedStages++;
          } else if (ev.status === 'skipped') {
            card.classList.remove('active');
            card.classList.add('skipped');
            indicator.className = 'status-indicator skipped';
            miniBar.style.width = '100%';
          } else if (ev.status === 'error') {
            card.classList.remove('active');
            card.classList.add('error');
            indicator.className = 'status-indicator error';
          }
        }

        const pct = Math.min(100, Math.round((completedStages / REAL_STAGE_COUNT) * 100));
        overallProgress.style.width = `${pct}%`;
        progressPercent.textContent = `${pct}%`;
      }

      if (ev.type === 'done') {
        overallProgress.style.width = '100%';
        progressPercent.textContent = '100%';
        progressEta.textContent = 'Complete';
        eventSource.close();
        populateResults(ev.result);
        setTimeout(() => switchScreen('result'), 800);
      }

      if (ev.type === 'error') {
        progressEta.textContent = `Error: ${ev.message}`;
        eventSource.close();
      }
    };

    eventSource.onerror = () => {
      progressEta.textContent = 'Connection lost — check server logs.';
      eventSource.close();
    };
  }

  // ================================================================
  //  RESULT SCREEN — populated from real pipeline output
  // ================================================================
  function formatSize(bytes) {
    if (bytes >= 1024 * 1024) return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
    if (bytes >= 1024) return `${(bytes / 1024).toFixed(1)} KB`;
    return `${bytes} B`;
  }

  function populateResults(result) {
    if (!result) return;

    const timeEl = document.getElementById('result-time');
    const pointsEl = document.getElementById('result-points');
    const facesEl = document.getElementById('result-faces');
    const wtEl = document.getElementById('result-watertight');

    if (timeEl) timeEl.textContent = `${result.total_time.toFixed(1)}s`;
    if (pointsEl) pointsEl.textContent = result.point_count != null
      ? result.point_count.toLocaleString() : '—';
    if (facesEl) facesEl.textContent = result.mesh_faces != null
      ? result.mesh_faces.toLocaleString() : '—';
    if (wtEl) wtEl.textContent = result.watertight ? 'Yes' : 'No';

    renderVolumeTable(result.volumes || [], result.scale);
    renderOutputFiles(result.files || []);
  }

  function renderVolumeTable(rows, scale) {
    const tbody = document.querySelector('#volume-table tbody');
    if (!tbody) return;
    tbody.innerHTML = '';

    rows.forEach(row => {
      const tr = document.createElement('tr');
      const tagClass = row.is_ref ? 'ref' : 'obj';
      const tagLabel = row.is_ref ? 'ArUco Ref' : 'Object';
      tr.innerHTML = `
        <td><span class="object-tag ${tagClass}">${tagLabel}</span></td>
        <td>${row.size_x_cm.toFixed(2)} cm</td>
        <td>${row.size_y_cm.toFixed(2)} cm</td>
        <td>${row.size_z_cm.toFixed(2)} cm</td>
        <td><strong>${row.real_vol_cm3.toFixed(1)}</strong></td>
        <td><span class="method-badge">${row.method}</span></td>
      `;
      tbody.appendChild(tr);
    });

    const scaleWrapper = document.querySelector('.scale-info');
    if (scaleWrapper) {
      if (scale) {
        scaleWrapper.style.display = '';
        const formulas = scaleWrapper.querySelectorAll('.scale-formula code');
        if (formulas[0]) {
          formulas[0].textContent =
            `k = V_real / V_mesh = ${scale.ref_real_vol_cm3.toFixed(2)} / ${scale.ref_mesh_vol.toFixed(6)} = ${scale.k.toFixed(2)} cm³/unit³`;
        }
        if (formulas[1]) {
          formulas[1].textContent = `s = k^(1/3) = ${scale.linear_scale.toFixed(3)} cm/unit`;
        }
      } else {
        scaleWrapper.style.display = 'none';
      }
    }
  }

  function buildFileTreeData(files) {
    const root = {};
    files.forEach(f => {
      const parts = f.path.split('/');
      let node = root;
      parts.forEach((part, i) => {
        if (i === parts.length - 1) {
          node.__files = node.__files || [];
          node.__files.push({ name: part, size: f.size });
        } else {
          node[part] = node[part] || {};
          node = node[part];
        }
      });
    });
    return root;
  }

  function renderFileTreeNode(node) {
    let html = '';
    Object.keys(node).filter(k => k !== '__files').sort().forEach(folder => {
      html += `
        <div class="file-folder open">
          <div class="folder-header">
            <i class="fas fa-chevron-down"></i>
            <i class="fas fa-folder-open"></i>
            <span>${folder}/</span>
          </div>
          <div class="folder-children">${renderFileTreeNode(node[folder])}</div>
        </div>`;
    });
    (node.__files || []).sort((a, b) => a.name.localeCompare(b.name)).forEach(f => {
      html += `<div class="file-item"><i class="fas fa-file"></i> <span>${f.name}</span> <span class="file-size">${formatSize(f.size)}</span></div>`;
    });
    return html;
  }

  function renderOutputFiles(files) {
    const container = document.querySelector('.file-tree');
    if (!container) return;

    if (files.length === 0) {
      container.innerHTML = '<p class="section-desc">No output files.</p>';
      return;
    }

    const tree = buildFileTreeData(files);
    container.innerHTML = `
      <div class="file-folder open">
        <div class="folder-header">
          <i class="fas fa-chevron-down"></i>
          <i class="fas fa-folder-open"></i>
          <span>output/</span>
        </div>
        <div class="folder-children">${renderFileTreeNode(tree)}</div>
      </div>`;

    bindFolderToggles();
  }

  function bindFolderToggles() {
    document.querySelectorAll('.folder-header').forEach(header => {
      header.addEventListener('click', () => {
        const folder = header.closest('.file-folder');
        const children = folder.querySelector('.folder-children');
        const isOpen = folder.classList.toggle('open');
        const chevron = header.querySelector('i:first-child');
        const folderIcon = header.querySelector('i:nth-child(2)');
        chevron.className = isOpen ? 'fas fa-chevron-down' : 'fas fa-chevron-right';
        folderIcon.className = isOpen ? 'fas fa-folder-open' : 'fas fa-folder';
        if (children) children.style.display = isOpen ? 'block' : 'none';
      });
    });
  }

  // Viewer tab buttons (placeholder 3D viewer — see hero-visual for real geometry)
  viewerBtns.forEach(btn => {
    btn.addEventListener('click', () => {
      viewerBtns.forEach(b => b.classList.remove('active'));
      btn.classList.add('active');

      const wireframeDisplay = document.getElementById('wireframe-display');
      const view = btn.dataset.view;

      wireframeDisplay.style.opacity = '0';
      wireframeDisplay.style.transform = 'scale(0.95)';
      setTimeout(() => {
        updateWireframeView(view);
        wireframeDisplay.style.opacity = '1';
        wireframeDisplay.style.transform = 'scale(1)';
      }, 200);
    });
  });

  function updateWireframeView(view) {
    const wireframeVase = document.querySelector('.wireframe-vase svg');
    const colors = {
      object: { start: '#6366f1', end: '#8b5cf6' },
      aruco: { start: '#f59e0b', end: '#f97316' },
      scene: { start: '#22c55e', end: '#10b981' },
      pointcloud: { start: '#38bdf8', end: '#0ea5e9' },
    };

    const c = colors[view] || colors.object;
    const grad = wireframeVase.querySelector('#meshGrad');
    if (grad) {
      grad.querySelector('stop:first-child').style.stopColor = c.start;
      grad.querySelector('stop:last-child').style.stopColor = c.end;
    }
  }

  // Restart button
  resultRestartBtn.addEventListener('click', () => {
    uploadedFiles = [];
    currentJobId = null;
    renderPreviews();
    switchScreen('input');
  });

  // Download button — real output archive from the finished job
  resultDownloadBtn.addEventListener('click', () => {
    if (!currentJobId) return;
    window.location.href = `/api/jobs/${currentJobId}/download`;
  });

  // ================================================================
  //  SMOOTH SCROLL INTERSECTION ANIMATIONS
  // ================================================================
  const animateOnScroll = new IntersectionObserver((entries) => {
    entries.forEach(entry => {
      if (entry.isIntersecting) {
        entry.target.style.opacity = '1';
        entry.target.style.transform = 'translateY(0)';
        animateOnScroll.unobserve(entry.target);
      }
    });
  }, { threshold: 0.05 });

  // Observe tech cards
  document.querySelectorAll('.tech-card').forEach((card, i) => {
    card.style.opacity = '0';
    card.style.transform = 'translateY(20px)';
    card.style.transition = `all 0.5s ${i * 0.08}s var(--ease-out)`;
    animateOnScroll.observe(card);
  });

  // Observe summary cards on result page
  document.querySelectorAll('.summary-card').forEach((card, i) => {
    card.style.opacity = '0';
    card.style.transform = 'translateY(20px)';
    card.style.transition = `all 0.5s ${i * 0.1}s var(--ease-out)`;
    animateOnScroll.observe(card);
  });
});
