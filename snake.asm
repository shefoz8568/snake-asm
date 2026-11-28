; ============================================================================
; snake.asm - a small Snake game for x86-64 Linux, written in NASM assembly.
;
; No libc: only raw Linux syscalls (read, write, ioctl, nanosleep, exit).
; The terminal is switched to non-canonical, no-echo mode with ioctl(TCGETS /
; TCSETS) and restored on exit.
;
; Build:  nasm -f elf64 snake.asm -o snake.o
;         ld -o snake snake.o
; Run:    ./snake
;
; Controls: WASD or arrow keys to move, q to quit.
; ============================================================================

BITS 64
default rel

; ---- syscall numbers (x86-64 Linux) ---------------------------------------
%define SYS_read        0
%define SYS_write       1
%define SYS_ioctl       16
%define SYS_nanosleep   35
%define SYS_exit        60

; ---- ioctl requests for struct termios ------------------------------------
%define TCGETS          0x5401
%define TCSETS          0x5402

; ---- playfield ------------------------------------------------------------
%define W               32              ; playfield width  (cells)
%define H               20              ; playfield height (cells)
%define CELLS           (W * H)
%define RB_MASK         1023            ; snake ring buffer has 1024 entries

%define TICK_NS         130000000       ; 130 ms per step

section .bss
    oldterm:    resb 64                 ; saved termios
    newterm:    resb 64                 ; termios used while playing
    outbuf:     resb 8192               ; one frame of output
    numtmp:     resb 16                 ; decimal conversion scratch
    board:      resb CELLS              ; 0 = empty, 1 = snake, 2 = food
    snakebuf:   resd 1024               ; ring buffer of body cell indexes
    inbuf:      resb 8
    tsleep:     resb 16                 ; struct timespec
    rng:        resq 1
    head:       resd 1                  ; ring buffer write index
    tail:       resd 1                  ; ring buffer read index
    slen:       resd 1                  ; snake length in cells
    dirx:       resd 1
    diry:       resd 1
    hx:         resd 1                  ; head x
    hy:         resd 1                  ; head y
    headcell:   resd 1                  ; head cell index (y * W + x)
    foodx:      resd 1
    foody:      resd 1
    score:      resd 1

section .rodata
    s_hide:      db 27, '[?25l'
    s_hide_len   equ $ - s_hide
    s_show:      db 27, '[?25h'
    s_show_len   equ $ - s_show
    s_clear:     db 27, '[2J', 27, '[H'
    s_clear_len  equ $ - s_clear
    s_score:     db 'Score: '
    s_score_len  equ $ - s_score
    s_help:      db '    WASD / arrows to move    q = quit', 13, 10
    s_help_len   equ $ - s_help
    s_over:      db 13, 10, 13, 10, '  Game over!  Final score: '
    s_over_len   equ $ - s_over
    s_winmsg:    db 13, 10, 13, 10, '  You win!  Final score: '
    s_win_len    equ $ - s_winmsg
    s_bye:       db 13, 10, 13, 10, '  Thanks for playing Snake.', 13, 10
    s_bye_len    equ $ - s_bye
    s_notty:     db 'snake: stdin is not a terminal', 10
    s_notty_len  equ $ - s_notty

section .text
global _start

; ---------------------------------------------------------------------------
; write_str: write rdx bytes from rsi to stdout
; ---------------------------------------------------------------------------
write_str:
    mov eax, SYS_write
    mov edi, 1
    syscall
    ret

; ---------------------------------------------------------------------------
; setup_term: non-canonical, no-echo, non-blocking reads on stdin;
; output post-processing off so the frame's explicit CR LF pairs stay as-is
; ---------------------------------------------------------------------------
setup_term:
    mov eax, SYS_ioctl
    xor edi, edi
    mov esi, TCGETS
    lea rdx, [oldterm]
    syscall
    test eax, eax
    js   no_tty

    lea rsi, [oldterm]
    lea rdi, [newterm]
    mov ecx, 15                 ; 15 dwords = 60 bytes
    rep movsd

    mov eax, [newterm + 12]     ; c_lflag
    and eax, 0xFFFFFFF5         ; clear ICANON (0x2) and ECHO (0x8)
    mov [newterm + 12], eax

    mov eax, [newterm]          ; c_iflag
    and eax, 0xFFFFFBFF         ; clear IXON (0x400)
    mov [newterm], eax

    mov eax, [newterm + 4]      ; c_oflag
    and eax, 0xFFFFFFFE         ; clear OPOST, so \n is not turned into \r\n
    mov [newterm + 4], eax

    mov byte [newterm + 17 + 6], 0  ; c_cc[VMIN]  = 0
    mov byte [newterm + 17 + 5], 0  ; c_cc[VTIME] = 0

    mov eax, SYS_ioctl
    xor edi, edi
    mov esi, TCSETS
    lea rdx, [newterm]
    syscall
    ret

no_tty:
    lea rsi, [s_notty]
    mov edx, s_notty_len
    call write_str
    mov eax, SYS_exit
    mov edi, 1
    syscall

; ---------------------------------------------------------------------------
; restore_term: put the terminal back the way we found it
; ---------------------------------------------------------------------------
restore_term:
    mov eax, SYS_ioctl
    xor edi, edi
    mov esi, TCSETS
    lea rdx, [oldterm]
    syscall
    lea rsi, [s_show]
    mov edx, s_show_len
    call write_str
    ret

; ---------------------------------------------------------------------------
; rand: 64-bit LCG, returns a pseudo random value in rax
; ---------------------------------------------------------------------------
rand:
    mov rax, [rng]
    mov rcx, 6364136223846793005
    imul rax, rcx
    mov rcx, 1442695040888963407
    add rax, rcx
    mov [rng], rax
    shr rax, 33
    ret

; ---------------------------------------------------------------------------
; place_food: put one food cell on a random empty square
; ---------------------------------------------------------------------------
place_food:
    mov r9d, 4000
.try:
    call rand
    xor edx, edx
    mov ecx, CELLS
    div rcx                     ; rdx = random value % CELLS
    mov rax, rdx
    cmp byte [board + rax], 0
    jne .next
    mov byte [board + rax], 2
    xor edx, edx
    mov ecx, W
    div ecx                     ; eax = y, edx = x
    mov [foody], eax
    mov [foodx], edx
    ret
.next:
    dec r9d
    jnz .try
    jmp win_report              ; board is full: nothing left to place

; ---------------------------------------------------------------------------
; step: advance the snake by one cell
; ---------------------------------------------------------------------------
step:
    mov eax, [hx]
    add eax, [dirx]
    mov ecx, [hy]
    add ecx, [diry]

    cmp eax, 0                  ; wall collisions
    jl  game_over
    cmp eax, W
    jge game_over
    cmp ecx, 0
    jl  game_over
    cmp ecx, H
    jge game_over

    mov [hx], eax
    mov [hy], ecx
    imul edx, ecx, W
    add edx, eax
    mov [headcell], edx

    movzx esi, byte [board + rdx]
    cmp esi, 1
    je  game_over               ; ran into itself
    cmp esi, 2
    je  .eat

    ; ---- plain move: new head, old tail freed
    mov byte [board + rdx], 1
    mov r8d, [tail]
    mov eax, [snakebuf + r8 * 4]
    mov byte [board + rax], 0
    inc r8d
    and r8d, RB_MASK
    mov [tail], r8d
    jmp .push

.eat:
    mov byte [board + rdx], 1
    add dword [score], 10
    inc dword [slen]
    call place_food             ; tail is not freed, so the snake grows

.push:
    mov edx, [headcell]
    mov r8d, [head]
    mov [snakebuf + r8 * 4], edx
    inc r8d
    and r8d, RB_MASK
    mov [head], r8d

    cmp dword [slen], CELLS     ; filled the whole board
    jge win_report
    ret

; ---------------------------------------------------------------------------
; draw: render one full frame with ANSI escape codes
; ---------------------------------------------------------------------------
draw:
    lea rdi, [outbuf]
    mov byte [rdi], 27          ; ESC [ H  (cursor home)
    mov byte [rdi + 1], '['
    mov byte [rdi + 2], 'H'
    add rdi, 3

    xor r8d, r8d                ; y
.row:
    mov byte [rdi], '#'         ; left wall
    inc rdi
    xor r9d, r9d                ; x
.col:
    mov eax, r8d
    imul eax, eax, W
    add eax, r9d
    mov dl, ' '
    movzx ecx, byte [board + rax]
    test ecx, ecx
    jz  .put
    mov dl, 'o'
    cmp ecx, 2
    je  .food
    cmp eax, [headcell]
    jne .put
    mov dl, '@'
    jmp .put
.food:
    mov dl, '*'
.put:
    mov [rdi], dl
    inc rdi
    inc r9d
    cmp r9d, W
    jl  .col
    mov byte [rdi], '#'         ; right wall
    mov byte [rdi + 1], 13
    mov byte [rdi + 2], 10
    add rdi, 3
    inc r8d
    cmp r8d, H
    jl  .row

    ; ---- status line: "Score: N    WASD / arrows to move    q = quit"
    lea rsi, [s_score]
    mov ecx, s_score_len
    rep movsb

    mov eax, [score]
    lea r10, [numtmp + 16]
.dig:
    xor edx, edx
    mov ecx, 10
    div ecx
    add dl, '0'
    dec r10
    mov [r10], dl
    test eax, eax
    jnz .dig
    lea rcx, [numtmp + 16]
    sub rcx, r10
    mov rsi, r10
    rep movsb

    lea rsi, [s_help]
    mov ecx, s_help_len
    rep movsb

    lea rsi, [outbuf]
    mov rdx, rdi
    sub rdx, rsi
    mov eax, SYS_write
    mov edi, 1
    syscall
    ret

; ---------------------------------------------------------------------------
; read_keys: drain pending input and update the direction
; ---------------------------------------------------------------------------
read_keys:
.loop:
    mov eax, SYS_read
    xor edi, edi
    lea rsi, [inbuf]
    mov edx, 1
    syscall
    cmp eax, 1
    jne .done                   ; 0 bytes: no key waiting

    mov al, [inbuf]
    cmp al, 'q'
    je  quit_game
    cmp al, 'Q'
    je  quit_game
    cmp al, 'w'
    je  .up
    cmp al, 'W'
    je  .up
    cmp al, 's'
    je  .down
    cmp al, 'S'
    je  .down
    cmp al, 'a'
    je  .left
    cmp al, 'A'
    je  .left
    cmp al, 'd'
    je  .right
    cmp al, 'D'
    je  .right
    cmp al, 27                  ; ESC: maybe an arrow key
    jne .loop

    mov eax, SYS_read
    xor edi, edi
    lea rsi, [inbuf]
    mov edx, 2
    syscall
    cmp eax, 2
    jl  .loop
    mov al, [inbuf + 1]
    cmp al, 'A'
    je  .up
    cmp al, 'B'
    je  .down
    cmp al, 'C'
    je  .right
    cmp al, 'D'
    je  .left
    jmp .loop

.up:
    cmp dword [diry], 1         ; no instant reversal
    je  .loop
    mov dword [dirx], 0
    mov dword [diry], -1
    jmp .loop
.down:
    cmp dword [diry], -1
    je  .loop
    mov dword [dirx], 0
    mov dword [diry], 1
    jmp .loop
.left:
    cmp dword [dirx], 1
    je  .loop
    mov dword [dirx], -1
    mov dword [diry], 0
    jmp .loop
.right:
    cmp dword [dirx], -1
    je  .loop
    mov dword [dirx], 1
    mov dword [diry], 0
    jmp .loop
.done:
    ret

; ---------------------------------------------------------------------------
; sleep_tick: wait TICK_NS nanoseconds
; ---------------------------------------------------------------------------
sleep_tick:
    mov qword [tsleep], 0
    mov rax, TICK_NS
    mov [tsleep + 8], rax
    mov eax, SYS_nanosleep
    lea rdi, [tsleep]
    xor esi, esi
    syscall
    ret

; ---------------------------------------------------------------------------
; print_num: print [score] in decimal
; ---------------------------------------------------------------------------
print_num:
    mov eax, [score]
    lea r10, [numtmp + 16]
.dig:
    xor edx, edx
    mov ecx, 10
    div ecx
    add dl, '0'
    dec r10
    mov [r10], dl
    test eax, eax
    jnz .dig
    mov rsi, r10
    lea rdx, [numtmp + 16]
    sub rdx, rsi
    jmp write_str

; ---------------------------------------------------------------------------
; endings
; ---------------------------------------------------------------------------
game_over:
    call draw
    lea rsi, [s_over]
    mov edx, s_over_len
    call write_str
    jmp finish_report

win_report:
    call draw
    lea rsi, [s_winmsg]
    mov edx, s_win_len
    call write_str

finish_report:
    call print_num
    lea rsi, [s_bye]
    mov edx, s_bye_len
    call write_str
    call restore_term
    mov eax, SYS_exit
    xor edi, edi
    syscall

quit_game:
    lea rsi, [s_bye]
    mov edx, s_bye_len
    call write_str
    call restore_term
    mov eax, SYS_exit
    xor edi, edi
    syscall

; ---------------------------------------------------------------------------
; _start: set up, initialise, run the game loop
; ---------------------------------------------------------------------------
_start:
    rdtsc                       ; seed the RNG from the cycle counter
    shl rdx, 32
    or  rax, rdx
    mov rcx, 0x9E3779B97F4A7C15
    xor rax, rcx
    or  rax, 1
    mov [rng], rax

    call setup_term

    lea rsi, [s_hide]           ; hide the cursor
    mov edx, s_hide_len
    call write_str
    lea rsi, [s_clear]          ; clear the screen
    mov edx, s_clear_len
    call write_str

    ; ---- initial snake: 3 cells at the centre, moving right
    mov dword [hx], W / 2
    mov dword [hy], H / 2
    mov dword [dirx], 1
    mov dword [diry], 0
    mov dword [slen], 3

    xor r8d, r8d                ; ring index
    mov ecx, W / 2 - 2          ; first body x
.init:
    mov eax, H / 2
    imul eax, eax, W
    add eax, ecx
    mov byte [board + rax], 1
    mov [snakebuf + r8 * 4], eax
    inc r8d
    inc ecx
    cmp ecx, W / 2
    jle .init

    mov dword [head], 3
    mov dword [tail], 0
    mov eax, H / 2
    imul eax, eax, W
    add eax, W / 2
    mov [headcell], eax

    call place_food

.main:
    call read_keys
    call step
    call draw
    call sleep_tick
    jmp .main
