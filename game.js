// Space Shooter Game - Raiden Style using Phaser 3
const config = {
    type: Phaser.AUTO,
    width: 600,
    height: 800,
    parent: 'game-container',
    backgroundColor: '#000011',
    physics: {
        default: 'arcade',
        arcade: {
            gravity: { y: 0 },
            debug: false
        }
    },
    scene: {
        preload: preload,
        create: create,
        update: update
    }
};

const game = new Phaser.Game(config);

// Game state
let player;
let cursors;
let wasd;
let bullets;
let enemyBullets;
let enemies;
let explosions;
let stars;
let score = 0;
let lives = 3;
let level = 1;
let lastFired = 0;
let isGameOver = false;
let isGameStarted = false;
let enemySpawnTimer;
let powerUps;
let currentWeaponLevel = 1;

// Preload assets - generate sprites programmatically
function preload() {
    // Generate player ship sprite
    const playerGraphics = this.make.graphics({ x: 0, y: 0, add: false });
    playerGraphics.fillStyle(0x00ffff);
    playerGraphics.fillTriangle(20, 0, 0, 50, 40, 50);
    playerGraphics.fillStyle(0x0088ff);
    playerGraphics.fillTriangle(15, 10, 10, 40, 20, 40);
    playerGraphics.fillStyle(0xff6600);
    playerGraphics.fillRect(17, 45, 6, 10);
    playerGraphics.generateTexture('player', 40, 60);
    
    // Generate enemy ship sprite (type 1 - fighter)
    const enemy1Graphics = this.make.graphics({ x: 0, y: 0, add: false });
    enemy1Graphics.fillStyle(0xff0000);
    enemy1Graphics.fillTriangle(0, 0, 30, 0, 15, 45);
    enemy1Graphics.fillStyle(0xff6600);
    enemy1Graphics.fillCircle(15, 20, 8);
    enemy1Graphics.fillStyle(0xffff00);
    enemy1Graphics.fillCircle(15, 15, 4);
    enemy1Graphics.generateTexture('enemy1', 30, 45);
    
    // Generate enemy ship sprite (type 2 - bomber)
    const enemy2Graphics = this.make.graphics({ x: 0, y: 0, add: false });
    enemy2Graphics.fillStyle(0x9900ff);
    enemy2Graphics.fillRect(0, 0, 50, 40);
    enemy2Graphics.fillStyle(0xcc66ff);
    enemy2Graphics.fillRect(10, 10, 30, 20);
    enemy2Graphics.fillStyle(0x00ff00);
    enemy2Graphics.fillCircle(25, 20, 6);
    enemy2Graphics.generateTexture('enemy2', 50, 40);
    
    // Generate enemy ship sprite (type 3 - fast attacker)
    const enemy3Graphics = this.make.graphics({ x: 0, y: 0, add: false });
    enemy3Graphics.fillStyle(0x00ff00);
    // Create diamond shape using path
    enemy3Graphics.beginPath();
    enemy3Graphics.moveTo(20, 2);
    enemy3Graphics.lineTo(38, 20);
    enemy3Graphics.lineTo(20, 38);
    enemy3Graphics.lineTo(2, 20);
    enemy3Graphics.closePath();
    enemy3Graphics.fillPath();
    enemy3Graphics.fillStyle(0xffffff);
    enemy3Graphics.fillCircle(20, 15, 5);
    enemy3Graphics.generateTexture('enemy3', 40, 40);
    
    // Generate bullet sprite (player)
    const bulletGraphics = this.make.graphics({ x: 0, y: 0, add: false });
    bulletGraphics.fillStyle(0x00ffff);
    bulletGraphics.fillRect(0, 0, 6, 20);
    bulletGraphics.fillStyle(0xffffff);
    bulletGraphics.fillRect(1, 0, 4, 15);
    bulletGraphics.generateTexture('bullet', 6, 20);
    
    // Generate enemy bullet sprite
    const enemyBulletGraphics = this.make.graphics({ x: 0, y: 0, add: false });
    enemyBulletGraphics.fillStyle(0xff0000);
    enemyBulletGraphics.fillCircle(5, 5, 5);
    enemyBulletGraphics.fillStyle(0xffff00);
    enemyBulletGraphics.fillCircle(5, 5, 3);
    enemyBulletGraphics.generateTexture('enemyBullet', 10, 10);
    
    // Generate explosion frames
    for (let i = 0; i < 8; i++) {
        const expGraphics = this.make.graphics({ x: 0, y: 0, add: false });
        const radius = 10 + i * 8;
        const alpha = 1 - i / 8;
        
        expGraphics.fillStyle(0xff6600, alpha);
        expGraphics.fillCircle(30, 30, radius);
        expGraphics.fillStyle(0xffff00, alpha);
        expGraphics.fillCircle(30, 30, radius * 0.6);
        expGraphics.fillStyle(0xffffff, alpha);
        expGraphics.fillCircle(30, 30, radius * 0.3);
        
        expGraphics.generateTexture(`explosion${i}`, 60, 60);
    }
    
    // Generate power-up sprite
    const powerUpGraphics = this.make.graphics({ x: 0, y: 0, add: false });
    powerUpGraphics.fillStyle(0xff00ff);
    powerUpGraphics.fillCircle(15, 15, 15);
    powerUpGraphics.fillStyle(0xffffff);
    powerUpGraphics.fillText('P', 8, 20, { fontSize: '16px', fontStyle: 'bold' });
    powerUpGraphics.generateTexture('powerup', 30, 30);
    
    // Generate star particles
    const starGraphics = this.make.graphics({ x: 0, y: 0, add: false });
    starGraphics.fillStyle(0xffffff);
    starGraphics.fillCircle(2, 2, 2);
    starGraphics.generateTexture('star', 4, 4);
}

function create() {
    // Create scrolling starfield background
    stars = this.physics.add.group();
    for (let i = 0; i < 150; i++) {
        const star = stars.create(
            Phaser.Math.Between(0, config.width),
            Phaser.Math.Between(0, config.height),
            'star'
        );
        star.setAlpha(Phaser.Math.FloatBetween(0.3, 1));
        star.depth = -1;
    }
    
    // Create player
    player = this.physics.add.sprite(config.width / 2, config.height - 100, 'player');
    player.setCollideWorldBounds(true);
    player.setDepth(10);
    
    // Create groups
    bullets = this.physics.add.group();
    enemyBullets = this.physics.add.group();
    enemies = this.physics.add.group();
    powerUps = this.physics.add.group();
    
    // Create explosion group
    explosions = this.add.group();
    
    // Setup controls
    cursors = this.input.keyboard.createCursorKeys();
    wasd = this.input.keyboard.addKeys({
        up: Phaser.Input.Keyboard.KeyCodes.W,
        down: Phaser.Input.Keyboard.KeyCodes.S,
        left: Phaser.Input.Keyboard.KeyCodes.A,
        right: Phaser.Input.Keyboard.KeyCodes.D
    });
    
    // Mouse/touch shooting
    this.input.on('pointerdown', () => {
        if (isGameStarted && !isGameOver) {
            fireBullet.call(this);
        }
    });
    
    // Space bar shooting
    this.input.keyboard.on('keydown-SPACE', () => {
        if (isGameStarted && !isGameOver) {
            fireBullet.call(this);
        }
    });
    
    // Collision handlers
    this.physics.add.collider(bullets, enemies, hitEnemy, null, this);
    this.physics.add.collider(player, enemies, hitPlayer, null, this);
    this.physics.add.collider(player, enemyBullets, hitPlayer, null, this);
    this.physics.add.collider(player, powerUps, collectPowerUp, null, this);
    
    // Enemy spawn timer
    enemySpawnTimer = this.time.addEvent({
        delay: 1500,
        callback: spawnEnemy,
        callbackScope: this,
        loop: true
    });
    
    // Hide start screen when game starts
    document.getElementById('start-btn').addEventListener('click', () => {
        document.getElementById('start-screen').style.display = 'none';
        isGameStarted = true;
    });
    
    document.getElementById('restart-btn').addEventListener('click', () => {
        restartGame.call(this);
    });
}

function update(time, delta) {
    if (!isGameStarted || isGameOver) return;
    
    // Scroll stars
    stars.children.iterate((star) => {
        star.y += 3 + (star.alpha * 2);
        if (star.y > config.height) {
            star.y = 0;
            star.x = Phaser.Math.Between(0, config.width);
        }
    });
    
    // Player movement
    const speed = 400;
    player.setVelocity(0);
    
    if (cursors.left.isDown || wasd.left.isDown) {
        player.setVelocityX(-speed);
    } else if (cursors.right.isDown || wasd.right.isDown) {
        player.setVelocityX(speed);
    }
    
    if (cursors.up.isDown || wasd.up.isDown) {
        player.setVelocityY(-speed);
    } else if (cursors.down.isDown || wasd.down.isDown) {
        player.setVelocityY(speed);
    }
    
    // Auto-fire when holding space
    if (this.input.keyboard.addKey(Phaser.Input.Keyboard.KeyCodes.SPACE).isDown) {
        if (time > lastFired + 150) {
            fireBullet.call(this);
            lastFired = time;
        }
    }
    
    // Clean up off-screen objects
    bullets.children.iterate((bullet) => {
        if (bullet && bullet.y < -50) {
            bullet.destroy();
        }
    });
    
    enemyBullets.children.iterate((bullet) => {
        if (bullet && bullet.y > config.height + 50) {
            bullet.destroy();
        }
    });
    
    enemies.children.iterate((enemy) => {
        if (enemy && enemy.y > config.height + 50) {
            enemy.destroy();
        }
    });
}

function fireBullet() {
    if (!player.active) return;
    
    const weaponLevels = {
        1: () => {
            const bullet = bullets.create(player.x, player.y - 30, 'bullet');
            bullet.setVelocityY(-800);
        },
        2: () => {
            const bullet1 = bullets.create(player.x - 10, player.y - 20, 'bullet');
            const bullet2 = bullets.create(player.x + 10, player.y - 20, 'bullet');
            bullet1.setVelocityY(-800);
            bullet2.setVelocityY(-800);
        },
        3: () => {
            const bullet1 = bullets.create(player.x, player.y - 30, 'bullet');
            const bullet2 = bullets.create(player.x - 15, player.y - 20, 'bullet');
            const bullet3 = bullets.create(player.x + 15, player.y - 20, 'bullet');
            bullet1.setVelocityY(-800);
            bullet2.setVelocityY(-750).setAngle(-10);
            bullet3.setVelocityY(-750).setAngle(10);
        }
    };
    
    if (weaponLevels[currentWeaponLevel]) {
        weaponLevels[currentWeaponLevel]();
    }
}

function spawnEnemy() {
    if (!isGameStarted || isGameOver) return;
    
    const types = [
        { texture: 'enemy1', health: 1, speed: 200, score: 100 },
        { texture: 'enemy2', health: 3, speed: 120, score: 300 },
        { texture: 'enemy3', health: 1, speed: 300, score: 200 }
    ];
    
    // Increase difficulty with level
    let availableTypes = types.slice(0, Math.min(level, 3));
    const type = Phaser.Utils.Array.GetRandom(availableTypes);
    
    const x = Phaser.Math.Between(30, config.width - 30);
    const enemy = enemies.create(x, -50, type.texture);
    enemy.setVelocityY(type.speed);
    enemy.health = type.health;
    enemy.scoreValue = type.score;
    enemy.maxHealth = type.health;
    
    // Add slight horizontal movement
    enemy.setVelocityX(Phaser.Math.Between(-50, 50));
    enemy.setCollideWorldBounds(true);
    enemy.setBounce(1, 0);
}

function hitEnemy(bullet, enemy) {
    bullet.destroy();
    enemy.health--;
    
    // Flash effect
    enemy.setTint(0xffffff);
    this.time.delayedCall(100, () => {
        if (enemy.active) {
            enemy.clearTint();
        }
    });
    
    if (enemy.health <= 0) {
        createExplosion(enemy.x, enemy.y);
        score += enemy.scoreValue;
        updateUI();
        
        // Chance to drop power-up
        if (Phaser.Math.Between(1, 100) <= 15) {
            const powerUp = powerUps.create(enemy.x, enemy.y, 'powerup');
            powerUp.setVelocityY(150);
        }
        
        enemy.destroy();
        
        // Level up every 1000 points
        if (score > 0 && score % 1000 === 0) {
            level++;
            updateUI();
            // Increase spawn rate
            enemySpawnTimer.delay = Math.max(500, 1500 - (level * 100));
        }
    }
}

function hitPlayer(player, object) {
    if (!player.active) return;
    
    object.destroy();
    lives--;
    currentWeaponLevel = 1;
    updateUI();
    
    createExplosion(player.x, player.y, 30);
    
    // Invincibility frames
    player.setAlpha(0.5);
    player.body.checkCollision.none = true;
    
    this.time.delayedCall(2000, () => {
        if (player.active) {
            player.setAlpha(1);
            player.body.checkCollision.none = false;
        }
    });
    
    if (lives <= 0) {
        gameOver.call(this);
    }
}

function collectPowerUp(player, powerUp) {
    powerUp.destroy();
    currentWeaponLevel = Math.min(3, currentWeaponLevel + 1);
    score += 50;
    updateUI();
    
    // Visual feedback
    const text = this.add.text(player.x, player.y - 30, 'POWER UP!', {
        fontSize: '20px',
        color: '#ff00ff',
        fontStyle: 'bold'
    });
    text.setDepth(100);
    
    this.tweens.add({
        targets: text,
        y: player.y - 60,
        alpha: 0,
        duration: 1000,
        onComplete: () => text.destroy()
    });
}

function createExplosion(x, y, scale = 1) {
    const frames = [];
    for (let i = 0; i < 8; i++) {
        frames.push({ key: `explosion${i}`, frame: 0 });
    }
    
    const explosion = explosions.create(x, y, 'explosion0');
    explosion.setScale(scale);
    explosion.setDepth(5);
    
    // Animate explosion
    let frameIndex = 0;
    const interval = setInterval(() => {
        if (frameIndex >= 8 || !explosion.active) {
            clearInterval(interval);
            if (explosion.active) {
                explosion.destroy();
            }
            return;
        }
        explosion.setTexture(`explosion${frameIndex}`);
        frameIndex++;
    }, 50);
}

function updateUI() {
    document.getElementById('score').textContent = score;
    document.getElementById('lives').textContent = lives;
    document.getElementById('level').textContent = level;
}

function gameOver() {
    isGameOver = true;
    enemySpawnTimer.remove();
    
    // Show game over screen
    document.getElementById('final-score').textContent = score;
    document.getElementById('game-over-screen').style.display = 'flex';
    
    // Destroy player
    player.destroy();
}

function restartGame() {
    // Reset game state
    score = 0;
    lives = 3;
    level = 1;
    currentWeaponLevel = 1;
    isGameOver = false;
    
    // Clear all enemies and bullets
    enemies.clear(true, true);
    bullets.clear(true, true);
    enemyBullets.clear(true, true);
    powerUps.clear(true, true);
    
    // Reset enemy spawn timer
    enemySpawnTimer.delay = 1500;
    enemySpawnTimer.reset({
        delay: 1500,
        callback: spawnEnemy,
        callbackScope: this,
        loop: true
    });
    
    // Create new player
    player = this.physics.add.sprite(config.width / 2, config.height - 100, 'player');
    player.setCollideWorldBounds(true);
    player.setDepth(10);
    
    // Hide game over screen
    document.getElementById('game-over-screen').style.display = 'none';
    
    updateUI();
}
