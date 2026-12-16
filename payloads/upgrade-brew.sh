b=$(command -v brew || echo /home/linuxbrew/.linuxbrew/bin/brew)
if [ -x "$b" ]; then "$b" update && "$b" upgrade && "$b" cleanup; fi
