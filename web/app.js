/* ================================================================
   VGGT 3D Reconstruction Pipeline — Application Logic
   Demo UI with simulated pipeline processing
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
  const confThreshold = document.getElementById('conf-threshold');
  const confValue = document.getElementById('conf-value');
  const startPipelineBtn = document.getElementById('start-pipeline-btn');

  // Processing
  const overallProgress = document.getElementById('overall-progress');
  const progressPercent = document.getElementById('progress-percent');
  const progressEta = document.getElementById('progress-eta');
  const terminalBody = document.getElementById('terminal-body');

  // Result
  const viewerBtns = document.querySelectorAll('.viewer-btn');
  const resultRestartBtn = document.getElementById('result-restart-btn');
  const resultDownloadBtn = document.getElementById('result-download-btn');

  // ── State ──
  let uploadedFiles = [];
  let processingTimer = null;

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
    const validExts = ['.jpg', '.jpeg', '.png', '.bmp', '.tiff', '.webp'];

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

  // Confidence slider
  if (confThreshold) {
    confThreshold.addEventListener('input', () => {
      if (confValue) confValue.textContent = `${confThreshold.value}%`;
    });
  }

  // Start pipeline
  startPipelineBtn.addEventListener('click', () => {
    // Pre-populate some demo images if none uploaded
    if (uploadedFiles.length === 0) {
      generateDemoImages();
    }
    switchScreen('processing');
    startProcessingAnimation();
  });

  function generateDemoImages() {
    // Simulate having images uploaded for demo
    uploadedFiles = [
      { name: 'view_001.jpg', size: 2400000 },
      { name: 'view_002.jpg', size: 2300000 },
      { name: 'view_003.jpg', size: 2500000 },
      { name: 'view_004.jpg', size: 2200000 },
      { name: 'view_005.jpg', size: 2600000 },
    ];
  }

  // ================================================================
  //  PROCESSING SCREEN — Animated pipeline
  // ================================================================
  const stageData = [
    {
      id: 1, name: 'Model Inference', duration: 3000,
      logs: [
        { text: '╔══════════════════════════════════════════════════════════╗', cls: 'term-dim' },
        { text: '║  VGGT Full Pipeline                                      ║', cls: 'term-dim' },
        { text: '╠══════════════════════════════════════════════════════════╣', cls: 'term-dim' },
        { text: '║  Device        : cuda:0 (NVIDIA RTX 4090)               ║', cls: 'term-info' },
        { text: '║  Input         : ./inputs/                              ║', cls: '' },
        { text: '║  Pred. mode    : pointmap                               ║', cls: '' },
        { text: '║  Conf. thresh  : 45.0                                   ║', cls: '' },
        { text: '╚══════════════════════════════════════════════════════════╝', cls: 'term-dim' },
        { text: '', cls: '' },
        { text: '[Stage 1] Loading VGGT-1B model (facebook/VGGT-1B)...', cls: 'term-info' },
        { text: '  Model loaded: 1.2B parameters on cuda:0', cls: '' },
        { text: '  Processing 5 input frames...', cls: '' },
        { text: '  Forward pass: 100% ████████████████████ 5/5 frames', cls: 'term-success' },
        { text: '  Predictions: world_points, depth, extrinsic, intrinsic', cls: '' },
        { text: '[DBG-stage] stage1 inference: 8.42s', cls: 'term-dim' },
      ]
    },
    {
      id: 2, name: 'PLY Export', duration: 2000,
      logs: [
        { text: '', cls: '' },
        { text: '[Stage 2] Exporting PLY point cloud...', cls: 'term-info' },
        { text: '  Confidence filter: percentile=45.0 → 84,231 / 134,400 pts retained', cls: '' },
        { text: '  Statistical outlier removal: k=20, σ=2.5 → 81,607 pts', cls: '' },
        { text: '  Saved: output/points.ply (12.4 MB)', cls: 'term-success' },
        { text: '[DBG-stage] stage2 export_ply: 1.87s', cls: 'term-dim' },
      ]
    },
    {
      id: 3, name: 'Clean & Extract', duration: 2500,
      logs: [
        { text: '', cls: '' },
        { text: '[Stage 3] Cleaning & extracting objects...', cls: 'term-info' },
        { text: '  RANSAC ground plane: normal=[0.002, -0.998, 0.063], inliers=12,841', cls: '' },
        { text: '  Leveling applied: rotation to Z-up', cls: '' },
        { text: '  Adaptive SOR: k=20, σ=2.5 → removed 1,204 outliers', cls: '' },
        { text: '  Floor removal: z_cut=-0.0842 → 67,231 pts remaining', cls: '' },
        { text: '  DBSCAN: eps=0.0127, min_pts=50 → 4 clusters', cls: '' },
        { text: '  ArUco ranking: cubeness×0.6 + bw_ratio×0.4', cls: '' },
        { text: '    cluster 0: score=0.234 → object', cls: '' },
        { text: '    cluster 2: score=0.871 → reference (ArUco)', cls: '' },
        { text: '  Saved: clean_objects/obj.ply, clean_objects/box.ply', cls: 'term-success' },
        { text: '[DBG-stage] stage3 clean_and_extract: 3.21s', cls: 'term-dim' },
      ]
    },
    {
      id: 4, name: 'Reconstruction', duration: 3000,
      logs: [
        { text: '', cls: '' },
        { text: '[Stage 4] Poisson surface reconstruction...', cls: 'term-info' },
        { text: '  Object (obj.ply): 42,187 pts → Poisson depth=9', cls: '' },
        { text: '    Normal estimation: k=30 neighbors', cls: '' },
        { text: '    Density filter: removed 1,847 low-density faces', cls: '' },
        { text: '    Cleanup: 0 degenerate, 12 duplicate triangles removed', cls: '' },
        { text: '    Result: 12,448 faces, 6,289 vertices', cls: 'term-success' },
        { text: '  Reference (box.ply): 18,403 pts → Poisson depth=8', cls: '' },
        { text: '    Result: 8,214 faces, 4,172 vertices', cls: 'term-success' },
        { text: '  Scene merge → scene_recon.ply', cls: '' },
        { text: '[DBG-stage] stage4 reconstruct: 5.64s', cls: 'term-dim' },
      ]
    },
    {
      id: 5, name: 'Watertight Repair', duration: 2500,
      logs: [
        { text: '', cls: '' },
        { text: '[Stage 5] Watertight repair...', cls: 'term-info' },
        { text: '  Object mesh: PyMeshFix fill_holes() → 14 boundary loops closed', cls: '' },
        { text: '    Face retention: 104.2% (524 faces added)', cls: '' },
        { text: '    Verification: is_watertight=True ✓', cls: 'term-success' },
        { text: '  Reference mesh: PyMeshFix fill_holes() → 6 boundary loops closed', cls: '' },
        { text: '    Face retention: 101.8% (148 faces added)', cls: '' },
        { text: '    Verification: is_watertight=True ✓', cls: 'term-success' },
        { text: '  Color transfer: cKDTree NN from recon vertices', cls: '' },
        { text: '  Scene merge: scene.ply, scene_colour.ply', cls: '' },
        { text: '[DBG-stage] stage5 watertight: 2.14s', cls: 'term-dim' },
      ]
    },
    {
      id: 6, name: 'Evaluation', duration: 2000,
      logs: [
        { text: '', cls: '' },
        { text: '[Stage 6] Multi-view evaluation...', cls: 'term-info' },
        { text: '  Capturing 38 screenshots per output...', cls: '' },
        { text: '    Elevations: -30°, 0°, +30° × 12 azimuths + top + bottom', cls: '' },
        { text: '    pointcloud/: 38 views ████████████████████ done', cls: 'term-success' },
        { text: '    scene/:      38 views ████████████████████ done', cls: 'term-success' },
        { text: '    object_0/:   38 views ████████████████████ done', cls: 'term-success' },
        { text: '    object_1/:   38 views ████████████████████ done', cls: 'term-success' },
        { text: '[DBG-stage] stage6 evaluation: 4.37s', cls: 'term-dim' },
      ]
    },
    {
      id: 7, name: 'Volume Computation', duration: 2500,
      logs: [
        { text: '', cls: '' },
        { text: '[Stage 7] Computing real-world volumes...', cls: 'term-info' },
        { text: '', cls: '' },
        { text: '── Loading meshes ──', cls: 'term-dim' },
        { text: '  object: watertight', cls: '' },
        { text: '  reference_box: watertight', cls: '' },
        { text: '', cls: '' },
        { text: '── Scale factor ──', cls: 'term-dim' },
        { text: '  ref mesh vol  = 0.003841 mesh-units³', cls: '' },
        { text: '  real ref vol  = 14.0³ = 2744.00 cm³', cls: '' },
        { text: '  k             = 714397.81 cm³/unit³', cls: '' },
        { text: '  linear_scale  = 89.434 cm/unit', cls: '' },
        { text: '', cls: '' },
        { text: '── Real-world dimensions & volumes ──', cls: 'term-dim' },
        { text: '  object       18.42×18.42×35.87 cm   4231.5 cm³   4.232 L   watertight', cls: 'term-success' },
        { text: '  reference    14.00×14.00×14.00 cm   2744.0 cm³   2.744 L   watertight', cls: 'term-success' },
        { text: '[DBG-stage] stage7 volumes: 0.89s', cls: 'term-dim' },
        { text: '', cls: '' },
        { text: '╔══════════════════════════════════════════════════════════╗', cls: 'term-success' },
        { text: '║  Pipeline Complete                                       ║', cls: 'term-success' },
        { text: '╠══════════════════════════════════════════════════════════╣', cls: 'term-success' },
        { text: '║  Total time    :  42.7s                                 ║', cls: 'term-success' },
        { text: '║  Inference     :   8.4s                                 ║', cls: 'term-success' },
        { text: '╚══════════════════════════════════════════════════════════╝', cls: 'term-success' },
      ]
    },
  ];

  function startProcessingAnimation() {
    // Reset all stages
    for (let i = 1; i <= 7; i++) {
      const card = document.getElementById(`stage-${i}`);
      card.classList.remove('active', 'completed');
      card.querySelector('.status-indicator').className = 'status-indicator pending';
      card.querySelector('.mini-bar').style.width = '0%';
    }
    overallProgress.style.width = '0%';
    progressPercent.textContent = '0%';
    progressEta.textContent = 'Estimating time...';
    if (terminalBody) {
      terminalBody.innerHTML = '<div class="terminal-line"><span class="term-prompt">$</span> <span class="term-cmd">python run.py --image_folder ./inputs/</span></div>';
    }

    processStage(0);
  }

  function processStage(stageIdx) {
    if (stageIdx >= stageData.length) {
      // All done!
      setTimeout(() => switchScreen('result'), 1200);
      return;
    }

    const stage = stageData[stageIdx];
    const card = document.getElementById(`stage-${stage.id}`);
    const indicator = card.querySelector('.status-indicator');
    const miniBar = card.querySelector('.mini-bar');

    // Mark as active
    card.classList.add('active');
    indicator.className = 'status-indicator active';

    // ETA
    const remaining = stageData.slice(stageIdx).reduce((s, st) => s + st.duration, 0);
    progressEta.textContent = `~${Math.ceil(remaining / 1000)}s remaining`;

    // Animate mini-bar and logs
    const logInterval = stage.duration / stage.logs.length;
    let logIdx = 0;

    const logTimer = setInterval(() => {
      if (logIdx < stage.logs.length) {
        const log = stage.logs[logIdx];
        const line = document.createElement('div');
        line.className = 'terminal-line';
        if (log.cls) {
          line.innerHTML = `<span class="${log.cls}">${escapeHtml(log.text)}</span>`;
        } else {
          line.textContent = log.text;
        }
        if (terminalBody) {
          terminalBody.appendChild(line);
          terminalBody.scrollTop = terminalBody.scrollHeight;
        }

        logIdx++;

        // Update mini bar
        const progress = logIdx / stage.logs.length;
        miniBar.style.width = `${progress * 100}%`;

        // Update overall progress
        const overallPct = ((stageIdx + progress) / stageData.length) * 100;
        overallProgress.style.width = `${overallPct}%`;
        progressPercent.textContent = `${Math.round(overallPct)}%`;
      }
    }, logInterval);

    // Complete after duration
    setTimeout(() => {
      clearInterval(logTimer);

      // Ensure bar fills
      miniBar.style.width = '100%';

      // Mark completed
      card.classList.remove('active');
      card.classList.add('completed');
      indicator.className = 'status-indicator completed';

      // Next stage
      processStage(stageIdx + 1);
    }, stage.duration);
  }

  function escapeHtml(text) {
    const div = document.createElement('div');
    div.textContent = text;
    return div.innerHTML;
  }

  // ================================================================
  //  RESULT SCREEN
  // ================================================================

  // Viewer tab buttons
  viewerBtns.forEach(btn => {
    btn.addEventListener('click', () => {
      viewerBtns.forEach(b => b.classList.remove('active'));
      btn.classList.add('active');

      // Change the wireframe display to show different visuals
      const wireframeDisplay = document.getElementById('wireframe-display');
      const view = btn.dataset.view;

      // Simple animation to indicate view switching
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

  // Folder toggles
  document.querySelectorAll('.folder-header').forEach(header => {
    header.addEventListener('click', () => {
      const folder = header.closest('.file-folder');
      folder.classList.toggle('open');
      const chevron = header.querySelector('i:first-child');
      const folderIcon = header.querySelector('i:nth-child(2)');
      if (folder.classList.contains('open')) {
        chevron.className = 'fas fa-chevron-down';
        folderIcon.className = 'fas fa-folder-open';
      } else {
        chevron.className = 'fas fa-chevron-right';
        folderIcon.className = 'fas fa-folder';
      }
    });
  });

  // File tree visibility
  document.querySelectorAll('.file-folder').forEach(folder => {
    const children = folder.querySelector('.folder-children');
    if (children && !folder.classList.contains('open')) {
      children.style.display = 'none';
    }
  });

  // Observe folder open/close
  const folderObserver = new MutationObserver(mutations => {
    mutations.forEach(mutation => {
      if (mutation.type === 'attributes' && mutation.attributeName === 'class') {
        const folder = mutation.target;
        const children = folder.querySelector('.folder-children');
        if (children) {
          children.style.display = folder.classList.contains('open') ? 'block' : 'none';
        }
      }
    });
  });

  document.querySelectorAll('.file-folder').forEach(folder => {
    folderObserver.observe(folder, { attributes: true });
  });

  // Restart button
  resultRestartBtn.addEventListener('click', () => {
    uploadedFiles = [];
    renderPreviews();
    switchScreen('input');
  });

  // Download button (demo — just a notification)
  resultDownloadBtn.addEventListener('click', () => {
    const btn = resultDownloadBtn;
    const origText = btn.innerHTML;
    btn.innerHTML = '<i class="fas fa-check"></i> <span>Demo — No actual download</span>';
    btn.style.borderColor = 'var(--c-success)';
    btn.style.color = 'var(--c-success)';
    setTimeout(() => {
      btn.innerHTML = origText;
      btn.style.borderColor = '';
      btn.style.color = '';
    }, 2000);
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
