// The width of a stored sample. The decoder takes 8- and 10-bit video (the Main profile's depths, K60-247): every memory, line buffer and bus that
// carries samples has PW bits a sample, an 8-bit one in the low 8.
package px_pkg;
    localparam int PW = 10;
endpackage
