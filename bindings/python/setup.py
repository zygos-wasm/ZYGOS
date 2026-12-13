from setuptools import setup, find_packages

setup(
    name="zygos",
    version="1.0.0",
    description="High-Performance Python SDK for ZYGOS WebAssembly Enterprise Runtime",
    author="ZYGOS Core Team",
    packages=find_packages(),
    python_requires=">=3.8",
    classifiers=[
        "Programming Language :: Python :: 3",
        "License :: OSI Approved :: Apache Software License",
        "Operating System :: OS Independent",
    ],
)
